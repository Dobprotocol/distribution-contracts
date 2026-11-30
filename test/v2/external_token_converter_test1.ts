import { ethers } from "hardhat";
import { SignerWithAddress } from "@nomiclabs/hardhat-ethers/signers";
import { BigNumber, Contract } from "ethers";
import { expect } from "chai";
import "@nomicfoundation/hardhat-chai-matchers";
import {
    deployStorage,
    deployPoolLogic,
    deployPoolMaster,
    deployParticipationPool,
    deployExternalToken,
} from "../utils/deploys";

const AddressZero = ethers.constants.AddressZero;
const parseEther = ethers.utils.parseEther;
const DEAD = "0x000000000000000000000000000000000000dEaD";

async function increaseTime(seconds: number) {
    await ethers.provider.send("evm_increaseTime", [seconds]);
    await ethers.provider.send("evm_mine", []);
}

async function now(): Promise<number> {
    return (await ethers.provider.getBlock("latest")).timestamp;
}

type Params = {
    externalToken: string;
    bToken: string;
    pool: string;
    lotSize: BigNumber;
    bPerLot: number;
    burnOnConvert: boolean;
    kyc: string;
    startTime: number;
    graceSeconds: number;
    beneficiary: string;
    creator: string;
};

// $DOBI case: 5,000 DOBI (18 dp) -> 3 B (0 dp); 533,400 B to the converter.
const LOT = parseEther("5000");
const B_PER_LOT = 3;

describe("ExternalTokenConverter", function () {
    let accounts: SignerWithAddress[];
    let deployer: SignerWithAddress;
    let creator: SignerWithAddress;
    let beneficiary: SignerWithAddress;
    let alice: SignerWithAddress;
    let bob: SignerWithAddress;
    let stranger: SignerWithAddress;

    let factory: Contract;
    let ext: Contract;   // burnable external token
    let bTok: Contract;  // stand-in B (plain ERC20) for unit tests
    let mockPool: Contract;

    let snapshotId: string;

    beforeEach(async function () {
        snapshotId = await ethers.provider.send("evm_snapshot", []);
        accounts = await ethers.getSigners();
        [deployer, creator, beneficiary, alice, bob, stranger] = accounts;

        factory = await (await ethers.getContractFactory("ExternalTokenConverterFactory")).deploy();
        ext = await (await ethers.getContractFactory("BurnableTestToken")).deploy(parseEther("1000000000"));
        bTok = await deployExternalToken(creator, "B", "B", "889000");
        mockPool = await (await ethers.getContractFactory("MockConverterPool")).deploy(bTok.address);

        await ext.transfer(alice.address, parseEther("100000"));
        await ext.transfer(bob.address, parseEther("100000"));
    });

    afterEach(async function () {
        await ethers.provider.send("evm_revert", [snapshotId]);
    });

    function baseParams(overrides: Partial<Params> = {}): Params {
        return {
            externalToken: ext.address,
            bToken: bTok.address,
            pool: mockPool.address,
            lotSize: LOT,
            bPerLot: B_PER_LOT,
            burnOnConvert: true,
            kyc: AddressZero,
            startTime: 0,
            graceSeconds: 0,
            beneficiary: beneficiary.address,
            creator: creator.address,
            ...overrides,
        };
    }

    async function create(p: Params, from: SignerWithAddress = creator): Promise<Contract> {
        const tx = await factory.connect(from).createConverter(p);
        const rc = await tx.wait();
        const ev = rc.events.find((e: any) => e.event === "ConverterCreated");
        return ethers.getContractAt("ExternalTokenConverter", ev.args.converter);
    }

    async function funded(p: Params, totalB: number): Promise<Contract> {
        const c = await create(p);
        await bTok.connect(creator).transfer(c.address, totalB);
        await c.connect(creator).activate(totalB);
        return c;
    }

    // ─── factory ──────────────────────────────────────────────────────────────

    it("factory deploys, indexes and emits ConverterCreated", async function () {
        const p = baseParams();
        await expect(factory.connect(creator).createConverter(p)).to.emit(factory, "ConverterCreated");
        const c = await factory.converters(0);
        expect(await factory.convertersCount()).to.equal(1);
        expect(await factory.isConverter(c)).to.equal(true);
        expect(await factory.convertersOfPool(mockPool.address)).to.deep.equal([c]);
        expect(await factory.convertersOfExternalToken(ext.address)).to.deep.equal([c]);
        const conv = await ethers.getContractAt("ExternalTokenConverter", c);
        expect(await conv.creator()).to.equal(creator.address);
        expect(await conv.beneficiary()).to.equal(beneficiary.address);
        expect(await conv.lotSize()).to.equal(LOT);
        expect(await conv.bPerLot()).to.equal(B_PER_LOT);
    });

    it("creator defaults to the caller", async function () {
        const c = await create(baseParams({ creator: AddressZero }), alice);
        expect(await c.creator()).to.equal(alice.address);
    });

    it("beneficiary defaults to the creator", async function () {
        const c = await create(baseParams({ beneficiary: AddressZero }));
        expect(await c.beneficiary()).to.equal(creator.address);
        const d = await create(baseParams({ beneficiary: AddressZero, creator: AddressZero }), alice);
        expect(await d.beneficiary()).to.equal(alice.address);
        const rc = await (await factory.connect(alice).createConverter(baseParams({ beneficiary: AddressZero, creator: AddressZero }))).wait();
        const ev = rc.events.find((e: any) => e.event === "ConverterCreated");
        expect(ev.args.beneficiary).to.equal(alice.address);
        expect(ev.args.creator).to.equal(alice.address);
    });

    it("rejects bad params", async function () {
        const C = await ethers.getContractFactory("ExternalTokenConverter");
        await expect(factory.createConverter(baseParams({ lotSize: BigNumber.from(0) })))
            .to.be.revertedWithCustomError(C, "ZeroAmount");
        await expect(factory.createConverter(baseParams({ bPerLot: 0 })))
            .to.be.revertedWithCustomError(C, "ZeroAmount");
        await expect(factory.createConverter(baseParams({ externalToken: bTok.address })))
            .to.be.revertedWithCustomError(C, "SameToken");
        // pool whose participation token is not bToken
        const otherPool = await (await ethers.getContractFactory("MockConverterPool")).deploy(ext.address);
        await expect(factory.createConverter(baseParams({ pool: otherPool.address })))
            .to.be.revertedWithCustomError(C, "PoolTokenMismatch");
    });

    // ─── ratio math ───────────────────────────────────────────────────────────

    it("DOBI parameters: 533,400 B = 177,800 lots, quote keeps the partial lot with the holder", async function () {
        const c = await funded(baseParams(), 533400);
        expect(await c.totalB()).to.equal(533400);
        expect(await c.lotsAvailable()).to.equal(177800);
        const q = await c.quote(parseEther("12345"));
        expect(q.lots).to.equal(2);
        expect(q.bOut).to.equal(6);
        expect(q.remainder).to.equal(parseEther("2345"));
    });

    it("convert takes exactly lots*lotSize, burns it and pays lots*bPerLot", async function () {
        const c = await funded(baseParams(), 533400);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        const supplyBefore = await ext.totalSupply();
        const aliceBefore = await ext.balanceOf(alice.address);

        await expect(c.connect(alice).convert(2))
            .to.emit(c, "Converted").withArgs(alice.address, 2, parseEther("10000"), 6);

        expect(await bTok.balanceOf(alice.address)).to.equal(6);
        expect(aliceBefore.sub(await ext.balanceOf(alice.address))).to.equal(parseEther("10000"));
        expect(supplyBefore.sub(await ext.totalSupply())).to.equal(parseEther("10000"));
        expect(await ext.balanceOf(c.address)).to.equal(0);
        expect(await c.bConverted()).to.equal(6);
        expect(await c.externalIn()).to.equal(parseEther("10000"));
        expect(await c.bAvailable()).to.equal(533394);
    });

    it("an amount below a lot cannot be converted; leftovers stay with the user", async function () {
        const c = await funded(baseParams(), 300);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await expect(c.connect(alice).convert(0)).to.be.revertedWithCustomError(c, "ZeroAmount");
        // alice holds 100,000 = 20 lots; spend 19, keep 5,000 - then give away 1 wei
        await c.connect(alice).convert(19);
        await ext.connect(alice).transfer(bob.address, 1);
        expect(await ext.balanceOf(alice.address)).to.equal(LOT.sub(1));
        await expect(c.connect(alice).convert(1)).to.be.reverted; // not enough balance
        expect(await bTok.balanceOf(alice.address)).to.equal(57);
    });

    // ─── exhaustion / invariant ───────────────────────────────────────────────

    it("never hands out more than totalB, even with extra B donated", async function () {
        const c = await funded(baseParams(), 30); // 10 lots
        await bTok.connect(creator).transfer(c.address, 7); // donation after activation
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await ext.connect(bob).approve(c.address, parseEther("100000"));

        await c.connect(alice).convert(8);
        await expect(c.connect(bob).convert(3)).to.be.revertedWithCustomError(c, "ExceedsAvailable");
        await c.connect(bob).convert(2);
        expect(await c.bAvailable()).to.equal(0);
        expect(await c.lotsAvailable()).to.equal(0);
        expect(await c.isOpen()).to.equal(false);
        await expect(c.connect(bob).convert(1)).to.be.revertedWithCustomError(c, "ExceedsAvailable");
        expect(await bTok.balanceOf(c.address)).to.equal(7);
        expect(await c.bConverted()).to.equal(await c.totalB());
    });

    // ─── activation / recover ─────────────────────────────────────────────────

    it("activation: creator only, once, whole lots, B must be here", async function () {
        const c = await create(baseParams());
        await expect(c.connect(creator).activate(30)).to.be.revertedWithCustomError(c, "BNotHere");
        await bTok.connect(creator).transfer(c.address, 31);
        await expect(c.connect(stranger).activate(30)).to.be.revertedWithCustomError(c, "NotCreator");
        await expect(c.connect(creator).activate(31)).to.be.revertedWithCustomError(c, "NotWholeLots");
        await expect(c.connect(creator).activate(0)).to.be.revertedWithCustomError(c, "ZeroAmount");
        await expect(c.connect(creator).activate(30)).to.emit(c, "Activated");
        await expect(c.connect(creator).activate(30)).to.be.revertedWithCustomError(c, "AlreadyActivated");
    });

    it("convert is closed before activation", async function () {
        const c = await create(baseParams());
        await bTok.connect(creator).transfer(c.address, 30);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await expect(c.connect(alice).convert(1)).to.be.revertedWithCustomError(c, "NotActivated");
    });

    it("creator recovers B before activation", async function () {
        const c = await create(baseParams());
        await bTok.connect(creator).transfer(c.address, 30);
        await expect(c.connect(stranger).recoverB()).to.be.revertedWithCustomError(c, "NotCreator");
        const before = await bTok.balanceOf(creator.address);
        await expect(c.connect(creator).recoverB()).to.emit(c, "BRecovered").withArgs(creator.address, 30);
        expect((await bTok.balanceOf(creator.address)).sub(before)).to.equal(30);
        await expect(c.connect(creator).recoverB()).to.be.revertedWithCustomError(c, "ZeroAmount");
    });

    it("cannot recover B after activation", async function () {
        const c = await funded(baseParams(), 30);
        await expect(c.connect(creator).recoverB()).to.be.revertedWithCustomError(c, "AlreadyActivated");
    });

    // ─── timing ───────────────────────────────────────────────────────────────

    it("grace period delays the opening", async function () {
        const c = await funded(baseParams({ graceSeconds: 3600 }), 30);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await expect(c.connect(alice).convert(1)).to.be.revertedWithCustomError(c, "NotOpen");
        await increaseTime(3601);
        await c.connect(alice).convert(1);
        expect(await bTok.balanceOf(alice.address)).to.equal(3);
    });

    it("startTime later than activation wins", async function () {
        const start = (await now()) + 10 * 24 * 3600;
        const c = await funded(baseParams({ startTime: start, graceSeconds: 60 }), 30);
        expect(await c.opensAt()).to.equal(start);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await increaseTime(9 * 24 * 3600);
        await expect(c.connect(alice).convert(1)).to.be.revertedWithCustomError(c, "NotOpen");
        await increaseTime(24 * 3600 + 1);
        await c.connect(alice).convert(1);
    });

    // ─── KYC ──────────────────────────────────────────────────────────────────

    it("KYC gate", async function () {
        const kyc = await (await ethers.getContractFactory("MockConverterKyc")).deploy();
        const c = await funded(baseParams({ kyc: kyc.address }), 30);
        await ext.connect(alice).approve(c.address, parseEther("100000"));
        await expect(c.connect(alice).convert(1)).to.be.revertedWithCustomError(c, "KycRequired");
        await kyc.setApproved(alice.address, true);
        await c.connect(alice).convert(1);
        expect(await bTok.balanceOf(alice.address)).to.equal(3);
    });

    // ─── burn vs dead ─────────────────────────────────────────────────────────

    it("dead mode sends the external token to 0x…dEaD (token without burn)", async function () {
        const plain = await deployExternalToken(deployer, "Plain", "PLN", parseEther("1000000").toString());
        await plain.transfer(alice.address, parseEther("10000"));
        const c = await funded(baseParams({ externalToken: plain.address, burnOnConvert: false }), 30);
        await plain.connect(alice).approve(c.address, parseEther("10000"));
        const supply = await plain.totalSupply();
        await c.connect(alice).convert(2);
        expect(await plain.balanceOf(DEAD)).to.equal(parseEther("10000"));
        expect(await plain.totalSupply()).to.equal(supply);
        expect(await bTok.balanceOf(alice.address)).to.equal(6);
    });

    it("burn mode on a token without burn() reverts (and moves nothing)", async function () {
        const plain = await deployExternalToken(deployer, "Plain", "PLN", parseEther("1000000").toString());
        await plain.transfer(alice.address, parseEther("10000"));
        const c = await funded(baseParams({ externalToken: plain.address, burnOnConvert: true }), 30);
        await plain.connect(alice).approve(c.address, parseEther("10000"));
        await expect(c.connect(alice).convert(1)).to.be.reverted;
        expect(await plain.balanceOf(alice.address)).to.equal(parseEther("10000"));
        expect(await c.bConverted()).to.equal(0);
    });

    it("burn mode rejects a burn() that does not reduce supply", async function () {
        const fake = await (await ethers.getContractFactory("FakeBurnToken")).deploy(parseEther("1000000"));
        await fake.transfer(alice.address, parseEther("10000"));
        const c = await funded(baseParams({ externalToken: fake.address }), 30);
        await fake.connect(alice).approve(c.address, parseEther("10000"));
        await expect(c.connect(alice).convert(1)).to.be.revertedWithCustomError(c, "BurnFailed");
    });

    it("rejects fee-on-transfer external tokens (both modes)", async function () {
        const fot = await (await ethers.getContractFactory("FeeOnTransferToken")).deploy(parseEther("1000000"));
        await fot.transfer(alice.address, parseEther("100000"));
        for (const burnOnConvert of [true, false]) {
            const c = await funded(baseParams({ externalToken: fot.address, burnOnConvert }), 30);
            await fot.connect(alice).approve(c.address, parseEther("100000"));
            await expect(c.connect(alice).convert(1))
                .to.be.revertedWithCustomError(c, "UnexpectedTransferAmount");
        }
    });

    // ─── forwarding guards (mock pool) ────────────────────────────────────────

    it("claimAndForward never moves B or the external token; forwards strays to the beneficiary", async function () {
        const c = await funded(baseParams(), 30);
        await expect(c.claimAndForward(bTok.address, [])).to.be.revertedWithCustomError(c, "NotForwardable");
        await expect(c.claimAndForward(ext.address, [])).to.be.revertedWithCustomError(c, "NotForwardable");
        const usdc = await deployExternalToken(deployer, "USD Coin", "USDC", "1000000");
        await expect(c.claimAndForward(usdc.address, [0])).to.be.revertedWithCustomError(c, "NothingToForward");
        await usdc.transfer(c.address, 1234);
        // the mock pool's claimBatch reverts; forwarding still happens
        await expect(c.connect(stranger).claimAndForward(usdc.address, [0, 1]))
            .to.emit(c, "Forwarded").withArgs(usdc.address, beneficiary.address, 1234);
        expect(await usdc.balanceOf(beneficiary.address)).to.equal(1234);
    });

    // ─── against a real DistributionPoolV2 ────────────────────────────────────

    describe("with a real DistributionPoolV2", function () {
        let operational: SignerWithAddress;
        let poolOwner: SignerWithAddress;
        let holder2: SignerWithAddress;
        let pool: Contract;
        let pt: Contract;
        // poolOwner 150 (moves all of it into the converter), holder2 90 -> supply 240
        const SHARES = [150, 90];
        const SUPPLY = 240;
        const afterCommission = (x: BigNumber) => x.mul(10000 - 50).div(10000);

        beforeEach(async function () {
            operational = accounts[7];
            poolOwner = accounts[8];
            holder2 = accounts[9];
            const _storage = await deployStorage(deployer);
            const [_pm, _pmc] = await deployPoolMaster(deployer, _storage);
            const _v2 = await deployPoolLogic(_storage, deployer, "DistributionPoolV2");
            await _pmc.connect(deployer).functions.initialize(1, 1, 1, operational.address, 300);
            await _pm.connect(deployer).functions.initialize(_pmc.address);
            await _pmc.connect(deployer).functions.addLogicVersion(_v2.address, 1, "DistributionPoolV2");
            await _pm.connect(deployer).functions.createPoolMasterTreasuryPool([operational.address], [100], "");
            const firstDistributionDate = Math.floor(Date.now() / 1000) - 100000;
            pool = await deployParticipationPool(
                _pm, _pmc, poolOwner, [poolOwner.address, holder2.address], SHARES, firstDistributionDate, 999, 20000
            );
            pt = await ethers.getContractAt("ParticipationToken", (await pool.functions.getParticipationToken())[0]);
        });

        async function realConverter(): Promise<Contract> {
            const c = await create(baseParams({ bToken: pt.address, pool: pool.address, creator: poolOwner.address }), poolOwner);
            await pt.connect(poolOwner).transfer(c.address, 150);
            await c.connect(poolOwner).activate(150);
            return c;
        }

        it("rejects a pool whose participation token is not bToken", async function () {
            const C = await ethers.getContractFactory("ExternalTokenConverter");
            await expect(factory.createConverter(baseParams({ pool: pool.address })))
                .to.be.revertedWithCustomError(C, "PoolTokenMismatch");
        });

        it("converted B is a normal participation balance; the pool's supply is untouched", async function () {
            const c = await realConverter();
            await ext.connect(alice).approve(c.address, parseEther("100000"));
            await c.connect(alice).convert(10);
            expect(await pt.balanceOf(alice.address)).to.equal(30);
            expect(await pt.balanceOf(c.address)).to.equal(120);
            expect(await pt.totalSupply()).to.equal(SUPPLY);
        });

        it("claimAndForward claims the converter's ERC20 share and forwards it to the beneficiary", async function () {
            const c = await realConverter();
            // alice converts 10 lots = 30 B before the round: converter keeps 120
            await ext.connect(alice).approve(c.address, parseEther("100000"));
            await c.connect(alice).convert(10);

            const usdc = await deployExternalToken(deployer, "USD Coin", "USDC", parseEther("1000000").toString());
            await pool.connect(poolOwner).functions.addExternalToken(usdc.address);
            const deposit = parseEther("1000");
            await usdc.transfer(pool.address, deposit);
            await (await pool.connect(poolOwner).functions.createDistribution(usdc.address)).wait();

            const total = afterCommission(deposit);
            const convShare = total.mul(120).div(SUPPLY);
            expect((await pool.functions.getClaimable(c.address, usdc.address, 0))[0]).to.equal(convShare);

            await expect(c.connect(stranger).claimAndForward(usdc.address, [0]))
                .to.emit(c, "Forwarded").withArgs(usdc.address, beneficiary.address, convShare);
            expect(await usdc.balanceOf(beneficiary.address)).to.equal(convShare);
            expect(await usdc.balanceOf(c.address)).to.equal(0);
            expect((await pool.functions.hasClaimed(c.address, usdc.address, 0))[0]).to.equal(true);

            // the converter's claim does not touch alice's: she claims her 30/240 herself
            await pool.connect(stranger).functions.claim(alice.address, usdc.address, 0);
            expect(await usdc.balanceOf(alice.address)).to.equal(total.mul(30).div(SUPPLY));

            // a second call has nothing to claim and nothing to forward
            await expect(c.claimAndForward(usdc.address, [0])).to.be.revertedWithCustomError(c, "NothingToForward");
        });

        it("claimAndForward handles native-coin rounds", async function () {
            const c = await realConverter();
            const deposit = parseEther("1");
            await pool.connect(stranger).functions.deposit({ value: deposit });
            await (await pool.connect(poolOwner).functions.createDistribution(AddressZero)).wait();
            const r = await pool.functions.getRound(AddressZero, 0);
            const convShare = r.totalAmount.mul(150).div(SUPPLY);

            const before = await ethers.provider.getBalance(beneficiary.address);
            await c.connect(stranger).claimAndForward(AddressZero, [0]);
            const after = await ethers.provider.getBalance(beneficiary.address);
            expect(after.sub(before)).to.equal(convShare);
        });

        it("B held before activation also earns, and is forwarded", async function () {
            const c = await create(baseParams({ bToken: pt.address, pool: pool.address, creator: poolOwner.address }), poolOwner);
            await pt.connect(poolOwner).transfer(c.address, 150);
            const usdc = await deployExternalToken(deployer, "USD Coin", "USDC", parseEther("1000000").toString());
            await pool.connect(poolOwner).functions.addExternalToken(usdc.address);
            await usdc.transfer(pool.address, parseEther("100"));
            await (await pool.connect(poolOwner).functions.createDistribution(usdc.address)).wait();
            await c.claimAndForward(usdc.address, [0]);
            expect(await usdc.balanceOf(beneficiary.address)).to.equal(afterCommission(parseEther("100")).mul(150).div(SUPPLY));
        });
    });
});
