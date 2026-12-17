// Prueba de punta a punta de los trades con permisos, SOLO testnet.
//
//   npx hardhat run scripts/e2e_permissioned_trades_base_sepolia.ts --network basesepolia
//
// Emisor = deployer. El comprador es una wallet nueva que vive lo que dura el
// script. Recorre: token que ya existe → wrapper con regimen → pool → compra
// rechazada → aprobar → compra → reventa bloqueada → reparto → cobro → unwrap.
import { ethers } from "hardhat";
import fs from "fs";

const FILE = "deploys/deploy_base_sepolia_v2.json";
const Zero = ethers.constants.AddressZero;
const eth = ethers.utils.parseEther;
const NEVER = "18446744073709551615";

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

/// Las RPC publicas tardan en ver lo que se acaba de minar.
async function until(what: string, check: () => Promise<boolean>) {
  for (let i = 0; i < 15; i++) {
    if (await check().catch(() => false)) return console.log(`  ok  ${what}`);
    await sleep(4000);
  }
  throw new Error(`NO se cumplio: ${what}`);
}

/// Debe fallar por ESTE error del contrato, no por cualquiera.
async function refuses(what: string, errorName: string, iface: any, call: () => Promise<any>) {
  const selector = iface.getSighash(errorName);
  for (let i = 0; i < 5; i++) {
    try {
      await call();
    } catch (e: any) {
      const raw = JSON.stringify(e, Object.getOwnPropertyNames(e)) + String(e?.error?.message);
      if (raw.includes(selector) || raw.includes(errorName)) return console.log(`  ok  ${what} (${errorName})`);
    }
    await sleep(4000);
  }
  throw new Error(`NO se rechazo con ${errorName}: ${what}`);
}

async function main() {
  if ((await ethers.provider.getNetwork()).chainId !== 84532) throw new Error("solo Base Sepolia");
  const d = JSON.parse(fs.readFileSync(FILE, "utf8"));
  const [issuer] = await ethers.getSigners();
  const buyer = ethers.Wallet.createRandom().connect(ethers.provider);
  const send = async (p: Promise<any>) => (await p).wait(2);

  console.log("1. el emisor ya tiene un token");
  const asset = await (await ethers.getContractFactory("WrapAsset")).deploy(eth("100000"));
  await asset.deployTransaction.wait(2);
  console.log(`  ${asset.address}`);

  console.log("2. wrapper con regimen y lockup");
  const wrappers = await ethers.getContractAt("ComplianceWrapperFactory", d.complianceWrapperFactory);
  await send(asset.approve(wrappers.address, eth("100000")));
  await until("allowance", async () => (await asset.allowance(issuer.address, wrappers.address)).gte(eth("100000")));
  const rc = await send(wrappers.createWrapper(asset.address, eth("1"), [issuer.address], [100000], {
    regime: ethers.utils.formatBytes32String("us_reg_d_506c"), lockup: 365 * 86400, maxHolders: 2000,
  }));
  const token = await ethers.getContractAt(
    "ComplianceWrappedToken", rc.events.find((e: any) => e.event === "WrapperCreated").args.token);
  console.log(`  ${token.address}`);
  await until("respaldo 1:1", async () => (await asset.balanceOf(token.address)).eq(eth("100000")));

  console.log("3. pool sobre el wrapper");
  const pm = await ethers.getContractAt("PoolMaster", d.poolMaster);
  const rp = await send(pm.createTreasuryPool([issuer.address], [1], [], "{}", token.address));
  const pool = await ethers.getContractAt(
    "DistributionPoolV2", rp.events.find((e: any) => e.event === "CreatePool").args.contractAddress);
  console.log(`  ${pool.address}`);
  await until("la pool puede tomar snapshots", async () => token.snapshotter(pool.address));

  console.log("4. venta");
  const sale = await (await ethers.getContractFactory("DobSale"))
    .deploy(Zero, token.address, eth("0.0000001"), 1500, issuer.address);
  await sale.deployTransaction.wait(2);
  await send(token.approve(sale.address, 1000));
  await send(issuer.sendTransaction({ to: buyer.address, value: eth("0.0006") }));
  const buy = () => sale.connect(buyer).callStatic.buyToken(1000, { value: eth("0.0001") });
  await refuses("compra de una wallet sin aprobar", "RecipientNotAllowed", token.interface, buy);
  await send(token.setApproval([buyer.address], NEVER));
  await until("wallet aprobada", async () => token.isAllowed(buyer.address));
  await send(sale.connect(buyer).buyToken(1000, { value: eth("0.0001") }));
  await until("el comprador tiene 1000 shares", async () => (await token.balanceOf(buyer.address)).eq(1000));
  await until("las 1000 estan bloqueadas", async () => (await token.lockedOf(buyer.address)).eq(1000));
  await refuses("reventa durante el lockup", "SharesLocked", token.interface,
    () => token.connect(buyer).callStatic.transfer(issuer.address, 1));
  await refuses("salir del wrapper sin permiso", "RedemptionsClosed", token.interface,
    () => token.connect(buyer).callStatic.unwrap(1));

  console.log("5. reparto");
  await send(issuer.sendTransaction({ to: pool.address, value: eth("0.0001") }));
  await send(pool.createDistribution(Zero));
  await send(pool.claim(buyer.address, Zero, 0));
  await until("el comprador cobro", async () => pool.hasClaimed(buyer.address, Zero, 0));

  console.log("6. el emisor recupera parte del token original");
  await send(token.unwrap(500));
  await until("500 de vuelta", async () => (await asset.balanceOf(issuer.address)).eq(eth("500")));

  // Lo que sobra vuelve: la llave del comprador se pierde al terminar.
  const gasPrice = (await ethers.provider.getGasPrice()).mul(3);
  const rest = (await buyer.getBalance()).sub(gasPrice.mul(21000)).sub(eth("0.00001"));
  if (rest.gt(0)) await buyer.sendTransaction({ to: issuer.address, value: rest, gasPrice, gasLimit: 21000 }).catch(() => {});

  d.permissionedE2E = { asset: asset.address, wrapper: token.address, pool: pool.address, sale: sale.address };
  fs.writeFileSync(FILE, JSON.stringify(d, null, 2) + "\n");
  console.log("\nTODO OK", d.permissionedE2E);
}

main().then(() => process.exit(0)).catch((e) => { console.error(e?.message || e); process.exit(1); });
