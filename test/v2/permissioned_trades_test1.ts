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

        it("counts every holder, the issuer's side included, and stops at the limit", async function () {
            t = await create({ regime, lockup: 0, maxHolders: 2 });
            expect(await t.holderCount()).to.equal(1); // the issuer holds the supply
            await t.connect(owner).setApproval([buyer.address, stranger.address], NEVER);
            await t.connect(owner).transfer(buyer.address, 10);
            await t.connect(buyer).transfer(buyer.address, 10); // to itself
            expect(await t.holderCount()).to.equal(2);
            await expect(t.connect(owner).transfer(stranger.address, 1))
                .to.be.revertedWithCustomError(t, "TooManyHolders");
            await t.connect(buyer).transfer(stranger.address, 10); // one leaves, one enters
            expect(await t.holderCount()).to.equal(2);
            await t.connect(stranger).transfer(owner.address, 10);
            expect(await t.holderCount()).to.equal(1);
            // A distributor counts like anybody else, and the role never moves the count.
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).transfer(seller.address, 5);
            expect(await t.holderCount()).to.equal(2);
            await t.connect(owner).setDistributor(seller.address, false);
            expect(await t.holderCount()).to.equal(2);
        });

        // Audit 2026-12-17, M-2: the PoC (zz_audit_poc.ts) inverted. Distributors can no longer be
        // used to hold more wallets than maxHolders or to free an investor's lockup.
        it("M-2: distributors neither escape maxHolders nor free a lockup", async function () {
            const signers = await ethers.getSigners();
            const [d1, d2] = [signers[6], signers[7]];
            const make = (maxHolders: number) =>
                factory.connect(owner).createToken([owner.address, seller.address], [400000, 600000],
                    { regime, lockup: 365 * DAY, maxHolders });
            // a cap table larger than the limit cannot even be minted
            await expect(make(1)).to.be.reverted;
            const ev = (await (await make(2)).wait()).events.find((e: any) => e.event === "PermissionedTokenCreated");
            t = await ethers.getContractAt("PermissionedParticipationToken", ev.args.token);
            expect(await t.holderCount()).to.equal(2); // the manager counts too
            await t.connect(owner).setApproval([buyer.address], NEVER);
            await expect(t.connect(seller).transfer(buyer.address, 1)).to.be.revertedWithCustomError(t, "SharesLocked");

            // (b) naming the locked investor a distributor does not free its lots
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).setDistributor(d1.address, true);
            await t.connect(owner).setDistributor(d2.address, true);
            expect(await t.lockedOf(seller.address)).to.equal(600000);
            await expect(t.connect(seller).transfer(d1.address, 300000))
                .to.be.revertedWithCustomError(t, "SharesLocked").withArgs(seller.address, 0);
            // (a) a distributor with shares is a holder: the third wallet does not fit
            await expect(t.connect(owner).transfer(d1.address, 10))
                .to.be.revertedWithCustomError(t, "TooManyHolders");
            // (c) disabling distributors never re-opens the count
            await t.connect(owner).setDistributor(seller.address, false);
            await t.connect(owner).setDistributor(d1.address, false);
            expect(await t.holderCount()).to.equal(2);
            expect(await t.lockedOf(seller.address)).to.equal(600000);
        });

        it("M-2 (c): turning a distributor back into an investor cannot exceed maxHolders", async function () {
            t = await create({ regime, lockup: 0, maxHolders: 2 });
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(owner).setApproval([buyer.address], NEVER);
            await t.connect(owner).transfer(seller.address, 5);
            expect(await t.holderCount()).to.equal(2);
            await expect(t.connect(owner).transfer(buyer.address, 1))
                .to.be.revertedWithCustomError(t, "TooManyHolders");
            await t.connect(owner).setDistributor(seller.address, false);
            expect(await t.holderCount()).to.equal(2);
            await expect(t.connect(owner).transfer(buyer.address, 1))
                .to.be.revertedWithCustomError(t, "TooManyHolders");
        });

        // Audit 2026-12-17, B-3.
        it("B-3: disabling a distributor voids its approvals; a manager's survive a transfer", async function () {
            t = await create(NO_RULES);
            await t.connect(owner).setDistributor(seller.address, true);
            await t.connect(seller).setApproval([buyer.address], NEVER);
            await t.connect(owner).setApproval([operational.address], NEVER);
            expect(await t.isAllowed(buyer.address)).to.equal(true);
            await t.connect(owner).setDistributor(seller.address, false);
            expect(await t.isAllowed(buyer.address)).to.equal(false);
            await expect(t.connect(owner).transfer(buyer.address, 1))
                .to.be.revertedWithCustomError(t, "RecipientNotAllowed");
            // a void approval is anybody's to redo, without NotYourApproval
            await t.connect(owner).setDistributor(stranger.address, true);
            await t.connect(stranger).setApproval([buyer.address], NEVER);
            expect(await t.isAllowed(buyer.address)).to.equal(true);
            // what the previous manager approved stays valid after a manager transfer
            await t.connect(owner).transferManager(creator.address);
            await t.connect(creator).acceptManager();
            expect(await t.isDistributor(owner.address)).to.equal(false);
            expect(await t.isAllowed(operational.address)).to.equal(true);
            expect(await t.isAllowed(owner.address)).to.equal(true);
        });

        it("B-6: an approval dated in the past reverts, now is valid, 0 removes, max 50 per call", async function () {
            t = await create(NO_RULES);
            const now = (await ethers.provider.getBlock("latest")).timestamp;
            await expect(t.connect(owner).setApproval([buyer.address], now - 1))
                .to.be.revertedWithCustomError(t, "InvalidApproval");
            // the next block is now+1: an `until` equal to that second is accepted
            await ethers.provider.send("evm_setNextBlockTimestamp", [now + 10]);
            await t.connect(owner).setApproval([buyer.address], now + 10);
            await t.connect(owner).setApproval([buyer.address], 0);
            expect((await t.approvals(buyer.address)).until).to.equal(0);
            const many = Array.from({ length: 51 }, () => ethers.Wallet.createRandom().address);
            await expect(t.connect(owner).setApproval(many, NEVER))
                .to.be.revertedWithCustomError(t, "InvalidApproval");
            await t.connect(owner).setApproval(many.slice(0, 50), NEVER);
            expect(await t.isAllowed(many[49])).to.equal(true);
        });

        it("B-5: a drifted holder count reverts with its own error instead of underflowing", async function () {
            t = await create(NO_RULES);
            await t.connect(owner).setApproval([buyer.address], NEVER);
            await t.connect(owner).transfer(buyer.address, 10);
            const count = await t.holderCount();
            expect(count).to.be.gt(0);
            // corrupt the counter on purpose (only possible with a node cheat)
            let slot = -1;
            for (let i = 0; i < 64 && slot < 0; i++) {
                const v = await ethers.provider.getStorageAt(t.address, i);
                if (ethers.BigNumber.from(v).eq(count)) {
                    await ethers.provider.send("hardhat_setStorageAt", [t.address, ethers.utils.hexValue(i), ethers.utils.hexZeroPad("0x0", 32)]);
                    if ((await t.holderCount()).eq(0)) slot = i;
                    else await ethers.provider.send("hardhat_setStorageAt", [t.address, ethers.utils.hexValue(i), v]);
                }
            }
            expect(slot).to.be.gte(0);
            await expect(t.connect(buyer).transfer(owner.address, 10))
                .to.be.revertedWithCustomError(t, "HolderCountDesync");
        });
    });

    describe("market venues (Uniswap v4 adapter and the like)", function () {
        const regime = ethers.utils.formatBytes32String("us_reg_d_506c");
        let t: Contract, p: Contract, venue: Contract;

        const setup = async (rules: any, relocks: boolean) => {
            const tx = await factory.connect(owner).createToken([owner.address, seller.address], [400000, 600000], rules);
            const ev = (await tx.wait()).events.find((e: any) => e.event === "PermissionedTokenCreated");
            t = await ethers.getContractAt("PermissionedParticipationToken", ev.args.token);
            p = await createPool(owner, t.address);
            venue = await (await ethers.getContractFactory("MockVenue")).deploy();
            await t.connect(owner).addVenue(venue.address, relocks);
            await t.connect(owner).setApproval([buyer.address, stranger.address], NEVER);
        };

        it("only the manager adds a venue, it must be a contract, and it is for good", async function () {
            await setup(NO_RULES, false);
            expect(await t.isVenue(venue.address)).to.equal(true);
            expect(await t.isAllowed(venue.address)).to.equal(true);
            expect(await t.venueCount()).to.equal(1);
            const other = await (await ethers.getContractFactory("MockVenue")).deploy();
            await expect(t.connect(stranger).addVenue(other.address, false))
                .to.be.revertedWithCustomError(t, "NotManager");
            await expect(t.connect(owner).addVenue(buyer.address, false)) // an EOA
                .to.be.revertedWithCustomError(t, "InvalidVenue").withArgs(buyer.address);
            await expect(t.connect(owner).addVenue(venue.address, true))
                .to.be.revertedWithCustomError(t, "InvalidVenue");
            await expect(t.connect(owner).setDistributor(venue.address, true))
                .to.be.revertedWithCustomError(t, "InvalidVenue");
            await t.connect(owner).setDistributor(other.address, true);
            await expect(t.connect(owner).addVenue(other.address, false))
                .to.be.revertedWithCustomError(t, "InvalidVenue");
            for (let i = 1; i < 8; i++) {
                const v = await (await ethers.getContractFactory("MockVenue")).deploy();
                await t.connect(owner).addVenue(v.address, false);
            }
            const ninth = await (await ethers.getContractFactory("MockVenue")).deploy();
            await expect(t.connect(owner).addVenue(ninth.address, false))
                .to.be.revertedWithCustomError(t, "InvalidVenue");
        });

        it("does not count for maxHolders and has no lockup", async function () {
            await setup({ regime, lockup: 30 * DAY, maxHolders: 3 }, false);
            const before = await t.holderCount(); // owner and seller
            await t.connect(owner).transfer(venue.address, 1000);
            expect(await t.holderCount()).to.equal(before);
            expect(await t.lockedOf(venue.address)).to.equal(0);
            await venue.send(t.address, buyer.address, 10);
            expect(await t.holderCount()).to.equal(before.add(1));
            await venue.send(t.address, buyer.address, 990); // the venue empties: nobody leaves
            expect(await t.holderCount()).to.equal(before.add(1));
        });

        it("a resale through the venue does not lock again, unless the issuer said so", async function () {
            await setup({ regime, lockup: 30 * DAY, maxHolders: 0 }, false);
            await t.connect(owner).transfer(venue.address, 100); // the issuer seeds the market
            await venue.send(t.address, buyer.address, 100);
            expect(await t.lockedOf(buyer.address)).to.equal(0);
            await t.connect(buyer).transfer(stranger.address, 100);

            await setup({ regime, lockup: 30 * DAY, maxHolders: 0 }, true);
            await t.connect(owner).transfer(venue.address, 100);
            await venue.send(t.address, buyer.address, 100);
            expect(await t.lockedOf(buyer.address)).to.equal(100);
            await expect(t.connect(buyer).transfer(stranger.address, 1))
                .to.be.revertedWithCustomError(t, "SharesLocked");
            // Selling INTO the venue still respects the seller's own lockup.
            await expect(t.connect(buyer).transfer(venue.address, 1))
                .to.be.revertedWithCustomError(t, "SharesLocked");
        });

        it("a contract with locked shares cannot become a venue (that would skip its lockup)", async function () {
            await setup({ regime, lockup: 30 * DAY, maxHolders: 0 }, false);
            const v = await (await ethers.getContractFactory("MockVenue")).deploy();
            await t.connect(owner).setApproval([v.address], NEVER);
            await t.connect(owner).transfer(v.address, 5);
            await expect(t.connect(owner).addVenue(v.address, false))
                .to.be.revertedWithCustomError(t, "InvalidVenue").withArgs(v.address);
            await travel(31 * DAY);
            await t.connect(owner).addVenue(v.address, false);
        });

        it("a holder that becomes a venue stops counting", async function () {
            await setup(NO_RULES, false);
            const v = await (await ethers.getContractFactory("MockVenue")).deploy();
            await t.connect(owner).setApproval([v.address], NEVER);
            await t.connect(owner).transfer(v.address, 5);
            const n = await t.holderCount();
            await t.connect(owner).addVenue(v.address, false);
            expect(await t.holderCount()).to.equal(n.sub(1));
        });

        it("payouts skip the venue's shares: they go to the real holders, nothing is stranded", async function () {
            await setup(NO_RULES, false);
            await t.connect(seller).transfer(venue.address, 200000); // 20% of the supply sits in the market
            await p.connect(stranger).deposit({ value: eth("1") });
            await p.connect(owner).createDistribution(Zero);
            expect(await t.venueBalanceAt(1)).to.equal(200000);
            const r = await p.getRound(Zero, 0);
            expect(r.totalSupplySnapshot).to.equal(800000);
            const total = r.totalAmount;
            expect(await p.getClaimable(venue.address, Zero, 0)).to.equal(0);
            await expect(p.connect(stranger).claim(venue.address, Zero, 0))
                .to.be.revertedWithCustomError(p, "NothingToClaim");
            await p.connect(stranger).claim(owner.address, Zero, 0);
            await p.connect(stranger).claim(seller.address, Zero, 0);
            expect((await p.getRound(Zero, 0)).totalClaimed).to.equal(total); // the whole round, no remainder
            expect(await ethers.provider.getBalance(venue.address)).to.equal(0);
            expect(await p.getTotalDistAmount(Zero)).to.equal(0);
        });

        it("a venue added after a round claims nothing from it; its part waits for the reclaim", async function () {
            await setup(NO_RULES, false);
            const late = await (await ethers.getContractFactory("MockVenue")).deploy();
            await t.connect(owner).setApproval([late.address], NEVER);
            await t.connect(seller).transfer(late.address, 100000);
            await p.connect(stranger).deposit({ value: eth("1") });
            await p.connect(owner).createDistribution(Zero);
            expect((await p.getRound(Zero, 0)).totalSupplySnapshot).to.equal(1000000); // not a venue yet
            await t.connect(owner).addVenue(late.address, false);
            expect(await p.getClaimable(late.address, Zero, 0)).to.equal(0);
            await p.connect(stranger).claim(owner.address, Zero, 0);
            await p.connect(stranger).claim(seller.address, Zero, 0);
            // claims never exceed the round: what the late venue would have had (10%) stays reserved
            const r = await p.getRound(Zero, 0);
            expect(r.totalAmount.sub(r.totalClaimed)).to.equal(r.totalAmount.div(10));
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
            expect(await w.holderCount()).to.equal(1); // the manager
            await w.connect(owner).setRedemptionsOpen(false);
            await w.connect(owner).unwrap(990); // the manager always can
            expect(await asset.balanceOf(w.address)).to.equal(0);
        });

        // Audit 2026-12-17, B-2: as in Stellar, a mint does not bring a removed or expired wallet back.
        it("B-2: wrap re-approves nobody that was removed or expired", async function () {
            await asset.connect(owner).approve(w.address, LOT.mul(10));
            await w.connect(owner).setApproval([buyer.address], NEVER);
            await w.connect(owner).setApproval([buyer.address], 0);
            await expect(w.connect(owner).wrap(buyer.address, 1))
                .to.be.revertedWithCustomError(w, "RecipientNotAllowed").withArgs(buyer.address);
            await w.connect(owner).setApproval([seller.address], (await now()) + DAY);
            await travel(2 * DAY);
            await expect(w.connect(owner).wrap(seller.address, 1))
                .to.be.revertedWithCustomError(w, "RecipientNotAllowed").withArgs(seller.address);
            // a wallet that never had an approval is approved by the mint, as before
            await w.connect(owner).wrap(stranger.address, 1);
            expect(await w.isAllowed(stranger.address)).to.equal(true);
        });

        // Audit 2026-12-17, I-4.
        it("I-4: wrap never takes the supply above PoolMaster's shares limit", async function () {
            const pmc = await ethers.getContractAt("PoolMasterConfig", await pm.getPoolMasterConfig());
            await pmc.connect(creator).setSharesLimit(1005);
            await asset.connect(owner).approve(w.address, LOT.mul(10));
            await w.connect(owner).wrap(owner.address, 5);
            await expect(w.connect(owner).wrap(owner.address, 1)).to.be.revertedWithCustomError(w, "InvalidRules");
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
