import { ethers } from "hardhat";
import { SignerWithAddress } from "@nomiclabs/hardhat-ethers/signers";
import { Contract } from "ethers";
import { expect } from "chai";
import "@nomicfoundation/hardhat-chai-matchers";
import { takeSnapshot, SnapshotRestorer } from "@nomicfoundation/hardhat-network-helpers";
import { deployStorage, deployPoolLogic, deployPoolMaster, deployTokenSaleMarket } from "../utils/deploys";

const Zero = ethers.constants.AddressZero;
const eth = ethers.utils.parseEther;
const NEVER = "18446744073709551615"; // uint64 max
const DAY = 86400;
const NO_RULES = { regime: ethers.constants.HashZero, lockup: 0, maxHolders: 0 };

const now = async () => (await ethers.provider.getBlock("latest")).timestamp;
const travel = async (seconds: number) => {
    await ethers.provider.send("evm_increaseTime", [seconds]);
    await ethers.provider.send("evm_mine", []);
};

describe("Permissioned trades", function () {
    // These tests move the shared EVM clock; the date-based ones later in the suite read it.
    let clock: SnapshotRestorer;
    before(async function () { clock = await takeSnapshot(); });
    after(async function () { await clock.restore(); });

    let creator: SignerWithAddress, operational: SignerWithAddress, owner: SignerWithAddress,
        seller: SignerWithAddress, buyer: SignerWithAddress, stranger: SignerWithAddress;
    let storage: Contract, pm: Contract, factory: Contract, token: Contract, pool: Contract;

    const createPool = async (signer: SignerWithAddress, tokenAddress: string) => {
        const tx = await pm.connect(signer).createTreasuryPool([signer.address], [1], [], "{}", tokenAddress);
        const ev = (await tx.wait()).events.find((e: any) => e.event === "CreatePool");
        return ethers.getContractAt("DistributionPoolV2", ev.args.contractAddress);
    };

    beforeEach(async function () {
        [creator, operational, owner, seller, buyer, stranger] = await ethers.getSigners();
        storage = await deployStorage(creator);
        let pmc: Contract;
        [pm, pmc] = await deployPoolMaster(creator, storage);
        const logic = await deployPoolLogic(storage, creator, "DistributionPoolV2");
        await pmc.initialize(1, 1, 1, operational.address, 50);
        await pmc.setSharesLimit(10_000_000); // as on Base mainnet
        await pm.initialize(pmc.address);
        await pmc.addLogicVersion(logic.address, 1, "DistributionPoolV2");
        await pm.createPoolMasterTreasuryPool([operational.address], [100], "");

        factory = await (await ethers.getContractFactory("PermissionedTokenFactory")).deploy(pm.address);
        const tx = await factory.connect(owner).createToken([owner.address, seller.address], [400000, 600000], NO_RULES);
        const ev = (await tx.wait()).events.find((e: any) => e.event === "PermissionedTokenCreated");
        token = await ethers.getContractAt("PermissionedParticipationToken", ev.args.token);
        pool = await createPool(owner, token.address);
    });

    it("sets the creator as manager and the cap table as allowed", async function () {
        expect(await token.manager()).to.equal(owner.address);
        expect(await token.isAllowed(seller.address)).to.equal(true);
        expect(await token.isAllowed(buyer.address)).to.equal(false);
        expect(await factory.isPermissionedToken(token.address)).to.equal(true);
        expect(await pool.getParticipationToken()).to.equal(token.address);
    });

    it("refuses a plain transfer to a wallet that is not allowed", async function () {
        await expect(token.connect(seller).transfer(buyer.address, 10))
            .to.be.revertedWithCustomError(token, "RecipientNotAllowed").withArgs(buyer.address);
        await token.connect(owner).setApproval([buyer.address], NEVER);
        await token.connect(seller).transfer(buyer.address, 10);
        expect(await token.balanceOf(buyer.address)).to.equal(10);
    });

    it("DobSale: the purchase reverts whole until the buyer is allowed", async function () {
        const sale = await (await ethers.getContractFactory("DobSale")).connect(seller)
            .deploy(Zero, token.address, eth("0.001"), 1500, operational.address);
        await token.connect(seller).approve(sale.address, 1000);

        await expect(sale.connect(buyer).buyToken(100, { value: eth("0.1") }))
            .to.be.revertedWithCustomError(token, "RecipientNotAllowed");
        expect(await ethers.provider.getBalance(sale.address)).to.equal(0);

        await token.connect(owner).setApproval([buyer.address], NEVER);
        await expect(sale.connect(buyer).buyToken(100, { value: eth("0.1") }))
            .to.changeEtherBalance(seller, eth("0.0985"));
        expect(await token.balanceOf(buyer.address)).to.equal(100);
    });

    it("TokenSaleMarket: same rule, same contract as today", async function () {
        const [logic, proxy] = await deployTokenSaleMarket(creator, operational, storage, 100);
        const market = logic.attach(proxy.address);
        await market.connect(seller).setSaleProperties(token.address, eth("0.001"), 1);
        await token.connect(seller).approve(market.address, 1000);

        await expect(market.connect(buyer).buyToken(5, seller.address, token.address, { value: eth("0.005") }))
            .to.be.revertedWithCustomError(token, "RecipientNotAllowed");
        await token.connect(owner).setApproval([buyer.address], NEVER);
        await market.connect(buyer).buyToken(5, seller.address, token.address, { value: eth("0.005") });
        expect(await token.balanceOf(buyer.address)).to.equal(5);
    });

    it("a removed holder keeps payouts and can sell, but cannot buy more", async function () {
        await token.connect(owner).setApproval([seller.address], 0);
        await pool.connect(stranger).deposit({ value: eth("1") });
        await pool.connect(owner).createDistribution(Zero);
        await pool.connect(stranger).claim(seller.address, Zero, 0);
        expect(await pool.hasClaimed(seller.address, Zero, 0)).to.equal(true);

        await token.connect(seller).transfer(owner.address, 100);
        await expect(token.connect(owner).transfer(seller.address, 1))
            .to.be.revertedWithCustomError(token, "RecipientNotAllowed");
    });

    it("only the manager edits the list, and hands it over in two steps", async function () {
        await expect(token.connect(stranger).setApproval([stranger.address], NEVER))
            .to.be.revertedWithCustomError(token, "NotDistributor");
        await token.connect(owner).transferManager(buyer.address);
        await expect(token.connect(stranger).acceptManager()).to.be.revertedWithCustomError(token, "NotManager");
        await token.connect(owner).setApproval([seller.address], NEVER); // still in charge
        await token.connect(buyer).acceptManager();
        await expect(token.connect(owner).setApproval([stranger.address], NEVER))
            .to.be.revertedWithCustomError(token, "NotDistributor");
        await token.connect(buyer).setApproval([stranger.address], NEVER);
    });

    it("a stranger's pool over this token cannot take snapshots", async function () {
        const rogue = await createPool(stranger, token.address);
        expect(await token.snapshotter(rogue.address)).to.equal(false);
        expect(await token.snapshotter(pool.address)).to.equal(true);
        await expect(token.connect(stranger).authorizeSnapshotter(stranger.address))
            .to.be.revertedWithCustomError(token, "NotDeployer");
        await expect(token.connect(stranger).mint_participants(1, [stranger.address], [1], false)).to.be.reverted;
    });

    describe("rules of the regime", function () {
        const regime = ethers.utils.formatBytes32String("us_reg_d_506c");
        let t: Contract;

        const create = async (rules: any) => {
            const tx = await factory.connect(owner).createToken([owner.address], [1000], rules);
            const ev = (await tx.wait()).events.find((e: any) => e.event === "PermissionedTokenCreated");
            return ethers.getContractAt("PermissionedParticipationToken", ev.args.token);
        };

        it("publishes the declared regime and refuses an absurd lockup", async function () {
            t = await create({ regime, lockup: 365 * DAY, maxHolders: 99 });
            const rules = await t.rules();
            expect(ethers.utils.parseBytes32String(rules.regime)).to.equal("us_reg_d_506c");
            expect(rules.lockup).to.equal(365 * DAY);
            expect(rules.maxHolders).to.equal(99);
            await expect(create({ regime, lockup: 5 * 365 * DAY + 1, maxHolders: 0 })).to.be.reverted;
        });

        it("an approval expires on its own, and the holder can still sell", async function () {
            t = await create(NO_RULES);
            const until = (await now()) + 10 * DAY;
            await t.connect(owner).setApproval([buyer.address], until);
            await t.connect(owner).transfer(buyer.address, 10);
            await travel(11 * DAY);
            expect(await t.isAllowed(buyer.address)).to.equal(false);
            await expect(t.connect(owner).transfer(buyer.address, 1))
                .to.be.revertedWithCustomError(t, "RecipientNotAllowed");
            await t.connect(buyer).transfer(owner.address, 10);
        });

        it("a distributor approves its own clients and cannot touch anybody else's", async function () {
            t = await create(NO_RULES);
            await expect(t.connect(stranger).setDistributor(stranger.address, true))
                .to.be.revertedWithCustomError(t, "NotManager");
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).setApproval([stranger.address], 0); // the issuer refused this one
            await t.connect(seller).setApproval([buyer.address], NEVER);
            expect((await t.approvals(buyer.address)).by).to.equal(seller.address);
            await expect(t.connect(seller).setApproval([stranger.address], NEVER))
                .to.be.revertedWithCustomError(t, "NotYourApproval").withArgs(stranger.address);
            await t.connect(owner).setApproval([buyer.address], 0); // the issuer always can
            await t.connect(owner).setDistributor(seller.address, false);
            await expect(t.connect(seller).setApproval([operational.address], NEVER))
                .to.be.revertedWithCustomError(t, "NotDistributor");
            await expect(t.connect(owner).setDistributor(owner.address, false)).to.be.reverted;
        });

        it("locks what the issuer sells, not what investors resell, and never the distributor", async function () {
            t = await create({ regime, lockup: 30 * DAY, maxHolders: 0 });
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).setApproval([buyer.address, stranger.address], NEVER);
            await t.connect(owner).transfer(seller.address, 500);
            expect(await t.lockedOf(seller.address)).to.equal(0);
            await t.connect(seller).transfer(buyer.address, 100);
            expect(await t.lockedOf(buyer.address)).to.equal(100);
            await expect(t.connect(buyer).transfer(stranger.address, 1))
                .to.be.revertedWithCustomError(t, "SharesLocked").withArgs(buyer.address, 0);

            await travel(20 * DAY);
            await t.connect(seller).transfer(buyer.address, 50); // second lot
            await travel(12 * DAY);
            expect(await t.lockedOf(buyer.address)).to.equal(50);
            await t.connect(buyer).transfer(stranger.address, 100);
            await expect(t.connect(buyer).transfer(stranger.address, 1))
                .to.be.revertedWithCustomError(t, "SharesLocked");
            expect(await t.lockedOf(stranger.address)).to.equal(0);
            await t.connect(stranger).transfer(owner.address, 100);
        });

        it("counts investors, not the issuer's side, and stops at the limit", async function () {
            t = await create({ regime, lockup: 0, maxHolders: 1 });
            expect(await t.holderCount()).to.equal(0);
            await t.connect(owner).setApproval([buyer.address, stranger.address], NEVER);
            await t.connect(owner).transfer(buyer.address, 10);
            await t.connect(buyer).transfer(buyer.address, 10); // to itself
            expect(await t.holderCount()).to.equal(1);
            await expect(t.connect(owner).transfer(stranger.address, 1))
                .to.be.revertedWithCustomError(t, "TooManyHolders");
            await t.connect(buyer).transfer(stranger.address, 10); // one leaves, one enters
            expect(await t.holderCount()).to.equal(1);
            await t.connect(stranger).transfer(owner.address, 10);
            expect(await t.holderCount()).to.equal(0);
            // A distributor that stops being one becomes an investor.
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).transfer(seller.address, 5);
            await t.connect(owner).setDistributor(seller.address, false);
            expect(await t.holderCount()).to.equal(1);
        });
    });

    describe("compliance wrapper over an existing token", function () {
        const LOT = eth("1");
        let wrappers: Contract, asset: Contract, w: Contract;

        const wrapIt = async (rules: any = NO_RULES, users = [owner.address], shares = [1000]) => {
            const tx = await wrappers.connect(owner).createWrapper(asset.address, LOT, users, shares, rules);
            const ev = (await tx.wait()).events.find((e: any) => e.event === "WrapperCreated");
            return ethers.getContractAt("ComplianceWrappedToken", ev.args.token);
        };

        beforeEach(async function () {
            wrappers = await (await ethers.getContractFactory("ComplianceWrapperFactory")).deploy(pm.address);
            asset = await (await ethers.getContractFactory("WrapAsset")).connect(owner).deploy(eth("5000"));
            await asset.connect(owner).approve(wrappers.address, eth("1000"));
            w = await wrapIt();
        });

        it("is fully backed and works as the pool's participation token", async function () {
            expect(await asset.balanceOf(w.address)).to.equal(eth("1000"));
            expect(await w.totalSupply()).to.equal(1000);
            expect(await wrappers.isWrapper(w.address)).to.equal(true);

            const p = await createPool(owner, w.address);
            await w.connect(owner).setApproval([buyer.address], NEVER);
            await w.connect(owner).transfer(buyer.address, 250);
            await p.connect(stranger).deposit({ value: eth("1") });
            await p.connect(owner).createDistribution(Zero);
            const before = await ethers.provider.getBalance(buyer.address);
            await p.connect(stranger).claim(buyer.address, Zero, 0);
            const paid = (await ethers.provider.getBalance(buyer.address)).sub(before);
            expect(paid).to.be.closeTo(eth("0.25"), eth("0.01")); // 25%, minus the pool commission
        });

        it("sells through DobSale only to approved wallets", async function () {
            const sale = await (await ethers.getContractFactory("DobSale")).connect(owner)
                .deploy(Zero, w.address, eth("0.001"), 1500, operational.address);
            await w.connect(owner).approve(sale.address, 1000);
            await expect(sale.connect(buyer).buyToken(100, { value: eth("0.1") }))
                .to.be.revertedWithCustomError(w, "RecipientNotAllowed");
            await w.connect(owner).setApproval([buyer.address], NEVER);
            await sale.connect(buyer).buyToken(100, { value: eth("0.1") });
            expect(await w.balanceOf(buyer.address)).to.equal(100);
        });

        it("only the manager adds shares, and always against the underlying", async function () {
            await expect(w.connect(stranger).wrap(stranger.address, 1)).to.be.revertedWithCustomError(w, "NotManager");
            await expect(w.connect(owner).wrap(owner.address, 1)).to.be.reverted; // no allowance
            await asset.connect(owner).approve(w.address, LOT.mul(5));
            await w.connect(owner).wrap(owner.address, 5);
            expect(await w.totalSupply()).to.equal(1005);
            expect(await asset.balanceOf(w.address)).to.equal(LOT.mul(1005));
        });

        it("investors redeem only when it is open and never locked shares", async function () {
            await asset.connect(owner).approve(wrappers.address, eth("1000"));
            w = await wrapIt({ ...NO_RULES, lockup: 10 * DAY });
            await w.connect(owner).setApproval([buyer.address], NEVER);
            await w.connect(owner).transfer(buyer.address, 10);
            await expect(w.connect(buyer).unwrap(10)).to.be.revertedWithCustomError(w, "RedemptionsClosed");
            await w.connect(owner).setRedemptionsOpen(true);
            await expect(w.connect(buyer).unwrap(10)).to.be.revertedWithCustomError(w, "SharesLocked");
            await travel(12 * DAY);
            await w.connect(buyer).unwrap(10);
            expect(await asset.balanceOf(buyer.address)).to.equal(LOT.mul(10));
            expect(await w.holderCount()).to.equal(0);
            await w.connect(owner).setRedemptionsOpen(false);
            await w.connect(owner).unwrap(990); // the manager always can
            expect(await asset.balanceOf(w.address)).to.equal(0);
        });

        it("sweeps the income and never the backing", async function () {
            await expect(w.connect(owner).sweep(asset.address)).to.be.revertedWithCustomError(w, "NothingToSweep");
            await asset.connect(owner).transfer(w.address, 7);
            await expect(w.connect(stranger).sweep(asset.address)).to.be.revertedWithCustomError(w, "NotManager");
            await expect(w.connect(owner).sweep(asset.address)).to.changeTokenBalance(asset, owner, 7);
            expect(await asset.balanceOf(w.address)).to.equal(eth("1000"));
            await stranger.sendTransaction({ to: w.address, value: 100 });
            await expect(w.connect(owner).sweep(Zero)).to.changeEtherBalance(owner, 100);
        });

        it("refuses an underlying that charges a fee on transfer", async function () {
            await asset.setFee(100);
            await asset.connect(owner).approve(wrappers.address, eth("1000"));
            await expect(wrapIt()).to.be.revertedWithCustomError(w, "NotBacked");
        });

        it("a permissioned underlying is wrapped in a second step", async function () {
            await asset.setRestricted(true);
            await asset.connect(owner).approve(wrappers.address, eth("1000"));
            await expect(wrapIt()).to.be.revertedWith("not allowed");
            w = await wrapIt(NO_RULES, [], []);
            const p = await createPool(owner, w.address); // a pool accepts zero shares
            await asset.setAllowed(w.address, true);
            await asset.connect(owner).approve(w.address, LOT.mul(10));
            await w.connect(owner).wrap(owner.address, 10);
            expect(await w.totalSupply()).to.equal(10);
            await p.connect(stranger).deposit({ value: eth("1") });
            await p.connect(owner).createDistribution(Zero);
        });
    });
});
