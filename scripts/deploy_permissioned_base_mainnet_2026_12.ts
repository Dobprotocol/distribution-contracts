// PERMISSIONED POOLS 2026-12 — logica DistributionPoolV2 3.1 en Base mainnet.
//
// 3.1 reparte sobre el supply menos lo que tienen los "venues" del token (p. ej. el
// adapter de un pool Uniswap v4), para que un venue no se lleve parte de cada ronda.
// Con un ParticipationToken normal se comporta igual que la 3.0.
// Solo la usan los pools NUEVOS (PoolMaster toma siempre la ultima version); los
// pools vivos siguen en su version. Las factories van aparte con
// deploy_permissioned_token_factory.ts.
//
//   npx hardhat run scripts/deploy_permissioned_base_mainnet_2026_12.ts --network base
import { ethers } from "hardhat";
import fs from "fs";

const DEPLOY_FILE = process.env.DEPLOY_FILE || "deploys/deploy_base_mainnet_v2.json";
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const send = async (p: any) => { const tx = await p; const r = await tx.wait(1); await sleep(3000); return r; };
// Base tarda en ver el codigo de un contrato recien desplegado (ver CLAUDE.md, trampa 7).
const retry = async <T>(what: string, fn: () => Promise<T>, tries = 6): Promise<T> => {
  for (let i = 1; ; i++) {
    try { return await fn(); }
    catch (e: any) {
      if (i >= tries) throw e;
      console.log(`    ${what}: intento ${i} fallo (${e.reason || e.message}); reintentando en 8s`);
      await sleep(8000);
    }
  }
};

async function main() {
  const d = JSON.parse(fs.readFileSync(DEPLOY_FILE, "utf8"));
  // Ensayo sobre una copia local de mainnet (anvil --fork-url ... --auto-impersonate):
  //   IMPERSONATE=1 DEPLOY_FILE=/tmp/x.json npx hardhat run ... --network localhost
  const s = process.env.IMPERSONATE
    ? await ethers.getSigner(d.deployer)
    : (await ethers.getSigners())[0];
  const bal0 = await s.getBalance();
  console.log("deployer:", s.address, "| balance:", ethers.utils.formatEther(bal0), "ETH");
  if (s.address.toLowerCase() !== String(d.deployer).toLowerCase()) {
    throw new Error(`el firmante ${s.address} no es el deployer del stack (${d.deployer})`);
  }
  if (d.permissioned_2026_12?.distributionPoolV2Logic) {
    console.log("ya desplegada:", d.permissioned_2026_12.distributionPoolV2Logic);
    return;
  }
  const storage = await ethers.getContractAt("EternalStorage", d.storage, s);
  const pmc = await ethers.getContractAt("PoolMasterConfig", d.poolMasterConfig, s);
  const owner = (await pmc.functions.owner())[0];
  if (owner.toLowerCase() !== s.address.toLowerCase()) throw new Error(`PoolMasterConfig.owner = ${owner}`);
  const verBefore = (await pmc.functions.getLatestVersionNumber())[0].toString();
  console.log("version actual:", verBefore);

  const V2 = await ethers.getContractFactory("DistributionPoolV2", s);
  const logic = await V2.deploy(d.storage);
  await logic.deployed();
  console.log("DistributionPoolV2 3.1:", logic.address, "tx", logic.deployTransaction.hash);
  const version = await retry("version", async () => (await logic.functions.getPoolVersion())[0]);
  if (version !== "3.1") throw new Error(`getPoolVersion() = ${version}, esperaba 3.1`);

  await retry("grantUserRole", () => send(storage.functions.grantUserRole(logic.address)));
  await retry("addLogic", () => send(pmc.functions.addLogic(logic.address, "DistributionPoolV2")));
  const verAfter = (await pmc.functions.getLatestVersionNumber())[0].toString();
  const [registered] = await pmc.functions.getLogicVersion(verAfter);
  if (verAfter === verBefore || registered.toLowerCase() !== logic.address.toLowerCase()) {
    throw new Error(`addLogic no quedo: version ${verAfter}, logic ${registered}`);
  }
  console.log(`version ${verBefore} -> ${verAfter}`);

  d.permissioned_2026_12 = {
    date: new Date().toISOString().slice(0, 10),
    distributionPoolV2Logic: logic.address,
    logicVersion: verAfter,
    previous: { distributionPoolV2Logic: d.distributionPoolV2Logic, logicVersion: d.logicVersion },
  };
  d.distributionPoolV2Logic = logic.address;
  d.logicVersion = verAfter;
  fs.writeFileSync(DEPLOY_FILE, JSON.stringify(d, null, 2) + "\n");
  console.log("gastado:", ethers.utils.formatEther(bal0.sub(await s.getBalance())), "ETH");
}

main().then(() => process.exit(0)).catch((e) => { console.error(e); process.exit(1); });
