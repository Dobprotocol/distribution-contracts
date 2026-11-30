# ExternalTokenConverter — entrada de un token externo a un pool de DobProtocol

## Qué es

Infraestructura genérica de DobProtocol. Un proyecto que **ya tiene un token en otro lado** (un agent
token de Virtuals, un ERC20 listado en Uniswap) abre una ruta on-chain hacia su pool: el holder
entrega el token externo y recibe el **participation token (B)** del pool a un ratio fijo. Es de una
vía e irreversible: el token externo se quema.

- `contracts/contract/dob/converter/ExternalTokenConverter.sol`: una ruta.
- `contracts/contract/dob/converter/ExternalTokenConverterFactory.sol`: despliega e indexa rutas;
  emite `ConverterCreated(converter, pool, externalToken, bToken, creator, beneficiary, lotSize, bPerLot)`
  para que el indexer las liste. Es permissionless: el indexer solo debe mostrar las rutas cuyo
  `creator` sea de confianza para ese pool (el owner del pool o quien tiene el B).

## Cómo funciona

- **Lotes enteros.** `lotSize` unidades del token externo → `bPerLot` unidades de B. Lo que no
  completa un lote se queda con el usuario. `quote(monto)` devuelve lotes, B y resto.
- **Quema.** Con `burnOnConvert = true` llama a `burn(uint256)` del token y verifica que bajó el
  `totalSupply`. Con `false` lo manda a `0x…dEaD`. Rechaza tokens con fee-on-transfer.
- **Ciclo de vida.**
  1. El `creator` despliega por la factory y deposita B.
  2. Antes de activar puede recuperarlo con `recoverB()`.
  3. `activate(totalB)` fija el B que la ruta puede entregar, que debe ser múltiplo de `bPerLot`.
     La ruta abre en `max(startTime, activación + graceSeconds)`.
  4. Desde ahí solo `convert(lotes)` saca B.
  - Invariante: `bConverted ≤ totalB ≤ B depositado`.
- **Sin poderes.** Sin owner, sin proxy, sin setters y sin rescate de B después de activar. El B que
  llegue después de activar queda inmovilizado, aunque sigue cobrando para el beneficiary.
- **Beneficiary por defecto.** `beneficiary = address(0)` significa el `creator`: como las shares no
  asignadas de un pool de DobProtocol, el ingreso del B que nadie convirtió es de quien lo puso.
- **Gate opcional.** `kyc` es un registro con `isApproved(address)`, mismo shape que `KycRegistry` de
  conductors-contracts; `address(0)` = sin gate.
- **Ingreso del B no convertido.** El B que espera en el converter es un holder más: cada ronda de
  `DistributionPoolV2` lo snapshotea y le debe su parte. `claimAndForward(token, roundIds)` es
  permissionless:
  - llama `claimBatch(converter, token, roundIds)` del pool, que paga siempre al shareholder;
  - reenvía todo el saldo de ese token al `beneficiary`;
  - `token = address(0)` es la moneda nativa;
  - nunca mueve B ni el token externo.

  Las rondas vencen (365 días por defecto) y después el admin del pool reclama lo no cobrado, así que
  el keeper del beneficiary tiene que llamarlo dentro de esa ventana.

## Contabilidad del pool: no se rompe

`ParticipationToken` es un ERC20 con snapshots (OZ `ERC20Snapshot`), sin lista de shareholders ni
hooks de pool. Transferir B al converter o desde él solo actualiza los checkpoints. El `sharesLimit`
del PoolMaster se aplica solo al crear el pool, no a las transferencias. La única condición es que el
token no esté pausado: el B de DOBI no lo está. El test usa un `DistributionPoolV2` real y verifica
que el B convertido cobra en la ronda siguiente como cualquier holder.

## Caso DOBI (Base mainnet, 8453)

| Parámetro | Valor |
|---|---|
| `externalToken` | $DOBI `0x931eF8053E997b1Bab68d1E900a061305c0Ff4FB` (18 dp; clon EIP-1167 del `AgentToken` de Virtuals, impl `0x082cb6e892dd0699b5f0d22f7d2e638bbada5d94`, verificado en Sourcify) |
| `bToken` | `0xCdB30AA64E705fe477462Db2933fcAf944495533` (0 dp, 889.000 de supply, no pausado) |
| `pool` | `0x4AB9E20FDC14dC63aB936D32d7967FBffe02258B` (DistributionPoolV2 «3.0») |
| `lotSize` / `bPerLot` | `5000e18` / `3` |
| `burnOnConvert` | `true`: el AgentToken tiene `burn(uint256)` y `burnFrom`, y `_burn` baja `totalSupply` |
| `totalB` | 533.400 (60%) = 177.800 lotes = 889 M $DOBI |
| `kyc` | `address(0)`: sin gate (decidido 2026-11-30) |
| `beneficiary` | `address(0)` = el `creator` (el dueño del B, `0xbda6…6220`) |

Reparto de B: 30% queda en DOBI (se transfiere directo, sin vesting), 10% airdrops y 60% al converter.
No hay tope por wallet.

**Impuesto de $DOBI.** El 1% de compra/venta del AgentToken solo se cobra cuando `from` o `to` es un
liquidity pool registrado (`isLiquidityPool`). Un `transferFrom` del holder al converter no paga
impuesto, y `burn` tampoco: el converter recibe el monto exacto. Si DOBI registrara el converter como
liquidity pool, `convert` revertiría con `UnexpectedTransferAmount`; no hay que hacerlo.

**Cobertura.** El supply de $DOBI es ~998,6 M, pero ~109,1 M están en `0x…dEaD` (quemados, sin
dueño). El circulante real es ~889,4 M y los 177.800 lotes cubren 889,0 M: prácticamente todo el
$DOBI que alguien puede canjear. La ruta es por orden de llegada; cuando se agota, `convert` revierte con
`ExceedsAvailable`. Una UI que cree converters debe calcular la tasa sobre el circulante, descontando
`0x…dEaD` y `address(0)`.

## Despliegue (lo hace el owner, no está automatizado)

1. `createConverter(params)` en la factory.
2. Transferir 533.400 B al converter.
3. `activate(533400)` desde el `creator`.
4. Programar el keeper de `claimAndForward(USDC, [rondas])` después de cada `createDistribution`.

## Desplegado en Base mainnet (2026-11-30)

- Fábrica: `0x6bFc9757C851FEf20ce8455B93e30aaf11b085B2` (CREATE2 vía `0x4e59…956C`, salt 0, código de `7d4da42`).
- Convertidor $DOBI → B: `0x3aBFb0b3D6c2150e41625B360Dcdb22DF82b985A`. Creador y beneficiario: `0xbda6…6220`. Lote de 5.000 $DOBI por 3 B, con burn, sin KYC.
- El convertidor tiene 533.400 B y **no está activado**. `activate(533400)` es irreversible y se llama cuando exista la UI de canje. Hasta entonces `recoverB()` devuelve los B.
- Revisión previa: antes del deploy se simuló todo en un fork de Base con el $DOBI y el B reales (canje de 1 lote: −5.000 $DOBI de supply, +3 B). De ahí salieron dos arreglos: el evento publicaba beneficiario 0 (PR #11), y la página de despliegue ahora toma la dirección del convertidor de `ConverterCreated` y comprueba el creador antes de enviar el B.
- Pendientes: UI de canje, keeper de `claimAndForward` (rondas vencen a los 365 días) y verificación en Sourcify (el build-info de `7d4da42` está en `artifacts/build-info`).
