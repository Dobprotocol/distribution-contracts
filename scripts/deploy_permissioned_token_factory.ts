// PermissionedTokenFactory — pools cuyos shares solo pueden recibir wallets aprobadas.
// ComplianceWrapperFactory — lo mismo sobre un token que ya existe.
//
//   npx hardhat run scripts/deploy_permissioned_token_factory.ts --network basesepolia
//   npx hardhat run scripts/deploy_permissioned_token_factory.ts --network base
//
// Una de cada por cadena, atadas al PoolMaster V2 (va en el constructor, sin owner ni
// `initialize`). Las activan `networks.permissioned_token_factory` y
// `networks.compliance_wrapper_factory` en la DB: con la columna en NULL el
// wizard no ofrece la opcion. El script solo imprime el UPDATE.
import { ethers } from "hardhat";
import fs from "fs";

type Cfg = { file: string; networkId: number };

const CONFIG: Record<string, Cfg> = {
  base: { file: "deploys/deploy_base_mainnet_v2.json", networkId: 8 },
  basesepolia: { file: "deploys/deploy_base_sepolia_v2.json", networkId: 6 }, // networks.id, no chain id
};
const BY_CHAIN: Record<number, string> = { 8453: "base", 84532: "basesepolia" };

async function main() {
  const chainId = (await ethers.provider.getNetwork()).chainId;
  const net = BY_CHAIN[chainId];
  if (!net) throw new Error(`no CONFIG for chain ${chainId}`);
  const cfg = CONFIG[net];
  const file = process.env.DEPLOY_FILE || cfg.file;
  const d = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, "utf8")) : {};
  if (!d.poolMaster) throw new Error(`${cfg.file} no tiene poolMaster`);
  if ((await ethers.provider.getCode(d.poolMaster)) === "0x") throw new Error(`no hay contrato en ${d.poolMaster}`);

  // Ensayo: IMPERSONATE=1 sobre anvil --fork-url ... --auto-impersonate (--network localhost)
  const s = process.env.IMPERSONATE ? await ethers.getSigner(d.deployer) : (await ethers.getSigners())[0];
  console.log(`red: ${net}`);
  console.log(`deployer: ${s.address} | balance: ${ethers.utils.formatEther(await s.getBalance())} ETH`);
  console.log(`poolMaster: ${d.poolMaster}`);

  const deploy = async (name: string) => {
    const c = await (await ethers.getContractFactory(name, s)).deploy(d.poolMaster);
    await c.deployed();
    console.log(`\n${name} desplegado en ${c.address}`);
    console.log(`  tx ${c.deployTransaction.hash}`);
    // Comprobacion real, no el eco de lo que acabamos de mandar. Las RPC
    // publicas tardan en ver el contrato nuevo: por eso los reintentos.
    for (let i = 0; ; i++) {
      try {
        const onChain = await c.poolMaster();
        if (onChain.toLowerCase() !== d.poolMaster.toLowerCase()) throw new Error("poolMaster no coincide");
        console.log(`  poolMaster on-chain = ${onChain}`);
        break;
      } catch (e) {
        if (i === 4) throw e;
        await new Promise((r) => setTimeout(r, 8000));
      }
    }
    return c.address as string;
  };

  // Se guarda una por una: si falla la segunda, la primera no se pierde.
  const save = () => fs.writeFileSync(file, JSON.stringify(d, null, 2) + "\n");
  if (!d.permissionedTokenFactory) { d.permissionedTokenFactory = await deploy("PermissionedTokenFactory"); save(); }
  if (!d.complianceWrapperFactory) { d.complianceWrapperFactory = await deploy("ComplianceWrapperFactory"); save(); }

  console.log(`\nguardado en ${file}`);
  console.log("\nfalta en la DB (no lo hace este script):");
  console.log(`  UPDATE networks SET permissioned_token_factory = '${d.permissionedTokenFactory}',`);
  console.log(`    compliance_wrapper_factory = '${d.complianceWrapperFactory}' WHERE id = ${cfg.networkId};`);
}

main().then(() => process.exit(0)).catch((e) => { console.error(e); process.exit(1); });
