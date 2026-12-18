// SPDX-License-Identifier: BSL-1.0
pragma solidity >=0.8.0 <0.9.0;

import "@openzeppelin/contracts/utils/math/SafeMath.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import "../../types/KeyPrefix.sol";
import "./BasePool.sol";

/// Minimal view of the snapshot-capable participation token (ParticipationToken).
interface IParticipationSnapshot {
    function snapshot() external returns (uint256);
    function balanceOfAt(address account, uint256 snapshotId) external view returns (uint256);
    function totalSupplyAt(uint256 snapshotId) external view returns (uint256);
}

/**
 * @title DistributionPoolV2
 * @notice Lazy, pull-based distribution logic — an EVM port of the Stellar
 *         `soro-splitter-v2` design.
 *
 *         Unlike the legacy {DistributionPool} (push model: an O(n) loop over
 *         every shareholder in one tx, which capped pools at a few hundred
 *         holders), V2 is O(1):
 *
 *           - `createDistribution(token)`  — admin snapshots the unallocated
 *             balance into a round (no per-holder loop).
 *           - `claim(shareholder,token,roundId)` — each holder pulls their
 *             pro-rata share (O(1) per claim).
 *
 *         This removes the gas ceiling, so V2 pools scale to 10,000+
 *         shareholders. V2 is pull-native: the legacy `distribute(address[])`
 *         push path is intentionally disabled (it reverts), keeping the
 *         deployed bytecode under the EIP-170 limit and the model unambiguous.
 *
 *         It extends {BasePool} (sharing deposits, withdrawals, commission /
 *         treasury plumbing, getters and the UUPS upgrade hooks) and keeps the
 *         `"distribution.pool"` storage namespace, so {PoolMaster} can create
 *         V2 pools with no factory changes. All new state lives in
 *         EternalStorage under APPEND-ONLY {KeyPrefix} entries.
 *
 *         Reserve accounting reuses the existing `KeyPrefix.distribution`
 *         accumulator, so `getTotalDistAmount` stays correct. Invariant:
 *           distribution[token] == Σ (round.totalAmount - round.totalClaimed)
 *                                    over active (non-reclaimed) rounds.
 */
contract DistributionPoolV2 is BasePool {
    using SafeMath for uint256;

    // ---- config defaults (mirror soro-splitter-v2) ----
    uint256 internal constant DEFAULT_MIN_INTERVAL = 12 hours;
    uint256 internal constant DEFAULT_CLAIM_DELAY = 0;
    uint256 internal constant DEFAULT_ROUND_EXPIRY = 365 days;
    uint256 internal constant DEFAULT_DIST_COMMISSION_BPS = 50; // 0.5%
    uint256 internal constant MAX_COMMISSION_BPS = 5000; // 50% hard cap
    // AUDIT 2026-08 (B-3): minimum time a round must stay claimable.
    uint256 internal constant MIN_CLAIM_WINDOW = 30 days;

    // ---- custom errors (smaller bytecode than require-strings) ----
    error TokenNotSet();
    error NothingToDistribute();
    error NoParticipationSupply();
    error AmountAfterCommissionZero();
    error DistributionTooSoon();
    error RoundNotFound();
    error AlreadyClaimed();
    error ClaimWindowNotOpen();
    error RoundExpired();
    error NothingToClaim();
    error NothingClaimed();
    error RoundNotExpired();
    error AlreadyReclaimed();
    error NothingToReclaim();
    error ExpiryMustBePositive();
    error OnlyCommissionRecipient();
    error CommissionTooHigh();
    error TransferFailed();
    error PushDisabled();
    error ExternalTokenAlreadySet();
    error NotAuthorizedToDistribute();

    // ---- events (indexed on the dimensions the indexer queries) ----
    event DistributionRoundCreated(
        address indexed token,
        uint256 indexed roundId,
        uint256 totalAmount,
        uint256 totalSupplySnapshot,
        uint256 commission,
        uint256 claimableFrom,
        uint256 expiresAt
    );
    event Claimed(
        address indexed token,
        uint256 indexed roundId,
        address indexed shareholder,
        uint256 amount
    );
    event RoundReclaimed(
        address indexed token,
        uint256 indexed roundId,
        uint256 remainder
    );
    event DistributionConfigUpdated(
        uint256 minIntervalSeconds,
        uint256 claimDelaySeconds,
        uint256 roundExpirySeconds
    );
    event DistributionCommissionUpdated(address indexed setter, uint256 bps);

    constructor(
        address _storage
    ) AccessStorageOwnableInitializable(_storage, "distribution.pool") {}

    function getPoolVersion()
        public
        pure
        virtual
        override
        returns (string memory)
    {
        return "3.1";
    }

    /**
     * @param _poolData json-serialized pool metadata
     * @param _addresses [operational, treasury, participationToken, owner]
     * @param _vars [commission, coef, intercept, nDistributions,
     *               firstDistributionDate, distributionInterval, goalAmount, poolType]
     */
    function initialize(
        string memory _poolData,
        address[4] memory _addresses,
        uint256[8] memory _vars
    ) public initializer {
        require(_vars[7] < 3, "unkown poolType");
        _transferOwnership(_addresses[3]);
        __base_init(_addresses, _vars);
        _setKeyString(address(0), "poolData", _poolData);
        // register chain currency for distributions
        _addDistConfig(address(0), _vars[4], _vars[3], _vars[5], _vars[6]);
    }

    //******************************* */
    // UUPS upgrade hooks (from LogicProxiable / LogicUpgrade)

    function _setImplementation(address newImplementation) internal override {
        _S.setAddress(_getImplementationSlot(), newImplementation);
    }

    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyOwner {}

    function getImplementation() public view override returns (address) {
        return _S.getAddress(_getImplementationSlot());
    }

    //******************************* */
    // external token registration

    function _addDistConfig(
        address _newToken,
        uint256 _firstDistributionDate,
        uint256 _nDistributions,
        uint256 _distributionInterval,
        uint256 _goalAmount
    ) internal {
        _S.setBool(_ptKey(KeyPrefix.externalTokenExists, _newToken), true);
        _S.setUint256(_ptKey(KeyPrefix.firstDistributionDate, _newToken), _firstDistributionDate);
        _S.setUint256(_ptKey(KeyPrefix.nDistributions, _newToken), _nDistributions);
        _S.setUint256(_ptKey(KeyPrefix.distributionInterval, _newToken), _distributionInterval);
        _S.setUint256(_ptKey(KeyPrefix.index, _newToken), 0);
        _S.setUint256(_ptKey(KeyPrefix.goalAmount, _newToken), _goalAmount);
        emit updateExternalTokenInfo(msg.sender, _newToken);
    }

    function addExternalToken(address _newToken) public hasAccess {
        if (_S.getBool(_ptKey(KeyPrefix.externalTokenExists, _newToken))) {
            revert ExternalTokenAlreadySet();
        }
        _addDistConfig(
            _newToken,
            _S.getUint256(_ptKey(KeyPrefix.firstDistributionDate, address(0))),
            _S.getUint256(_ptKey(KeyPrefix.nDistributions, address(0))),
            _S.getUint256(_ptKey(KeyPrefix.distributionInterval, address(0))),
            _S.getUint256(_ptKey(KeyPrefix.goalAmount, address(0)))
        );
    }

    function addExternalTokenWithConfig(
        address _newToken,
        uint256 firstDistributionDate,
        uint256 nDistributions,
        uint256 distributionInterval,
        uint256 goalAmount
    ) external hasAccess {
        if (_S.getBool(_ptKey(KeyPrefix.externalTokenExists, _newToken))) {
            revert ExternalTokenAlreadySet();
        }
        _addDistConfig(
            _newToken,
            firstDistributionDate,
            nDistributions,
            distributionInterval,
            goalAmount
        );
    }

    //******************************* */
    // disabled legacy push interface (V2 is pull-native)

    function canDistribute(address) public view override returns (bool) {
        return true;
    }

    function distribute(address[] memory, address) public override {
        revert PushDisabled();
    }

    //******************************* */
    // round / claim key helpers (reuse _nameSpace; no AccessStorage change)

    function _rKey(
        KeyPrefix _prefix,
        address _token,
        uint256 _roundId
    ) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(_nameSpace, _prefix, _token, _roundId));
    }

    function _rcKey(
        KeyPrefix _prefix,
        address _token,
        uint256 _roundId,
        address _user
    ) internal view returns (bytes32) {
        return
            keccak256(
                abi.encodePacked(_nameSpace, _prefix, _token, _roundId, _user)
            );
    }

    //******************************* */
    // config getters (lazy defaults)

    function _distConfigSet() internal view returns (bool) {
        return _S.getBool(_pKey(KeyPrefix.distConfigSet));
    }

    function _minInterval() internal view returns (uint256) {
        if (_distConfigSet()) {
            return _S.getUint256(_pKey(KeyPrefix.minIntervalSeconds));
        }
        return DEFAULT_MIN_INTERVAL;
    }

    function _claimDelay() internal view returns (uint256) {
        if (_distConfigSet()) {
            return _S.getUint256(_pKey(KeyPrefix.claimDelaySeconds));
        }
        return DEFAULT_CLAIM_DELAY;
    }

    function _roundExpiry() internal view returns (uint256) {
        if (_distConfigSet()) {
            return _S.getUint256(_pKey(KeyPrefix.roundExpirySeconds));
        }
        return DEFAULT_ROUND_EXPIRY;
    }

    function _distCommissionBps() internal view returns (uint256) {
        if (_S.getBool(_pKey(KeyPrefix.distCommissionSet))) {
            return _S.getUint256(_pKey(KeyPrefix.distCommissionBps));
        }
        return DEFAULT_DIST_COMMISSION_BPS;
    }

    //******************************* */
    // transfers

    /**
     * AUDIT 2026-08 (B-4). This used to call `IERC20.transfer` through the typed
     * interface, which makes the ABI decoder demand a 32-byte bool back. USDT
     * and other pre-EIP-20-final tokens return NOTHING, so the decode reverts
     * and every claim, commission payment and reclaim on such a token is
     * permanently stuck — with the funds already in the pool. The low-level call
     * below accepts both shapes: empty return data means success, a returned
     * word must decode to true.
     */
    function _transferOut(
        address _token,
        address _to,
        uint256 _amount
    ) internal {
        bool success;
        if (_token == address(0)) {
            success = _sendTo(_to, _amount);
        } else {
            (bool ok, bytes memory ret) = _token.call(
                abi.encodeWithSelector(IERC20.transfer.selector, _to, _amount)
            );
            success = ok && (ret.length == 0 || abi.decode(ret, (bool)));
        }
        if (!success) {
            revert TransferFailed();
        }
    }

    //******************************* */
    // create distribution (O(1))

    function _canCreateDistribution(
        address _token
    ) internal view returns (bool) {
        uint256 count = getStateVariableTokenUint256(
            uint256(KeyPrefix.roundCount),
            _token
        );
        if (count == 0) {
            return true;
        }
        uint256 minInt = _minInterval();
        if (minInt == 0) {
            return true;
        }
        uint256 last = getStateVariableTokenUint256(
            uint256(KeyPrefix.lastRoundCreatedAt),
            _token
        );
        return block.timestamp >= last.add(minInt);
    }

    /**
     * total balance of `token` held by this pool that is not reserved by an
     * active round (and, for native, net of prepay/gas). Available for a new
     * distribution. Mirrors DistributionPool.getTotalDistAmount.
     */
    function getTotalDistAmount(
        address token
    ) public view returns (uint256) {
        uint256 reserved = getStateVariableTokenUint256(
            uint256(KeyPrefix.distribution),
            token
        );
        if (token == address(0)) {
            return getEffectiveBalance() - reserved;
        }
        return IERC20(token).balanceOf(address(this)) - reserved;
    }

    /**
     * core round creation, no time-gating (used by both the gated external
     * entrypoint and the scheduled trigger).
     */
    function _doCreateDistribution(
        address _token
    ) internal returns (uint256 roundId) {
        if (
            _token != address(0) &&
            !_S.getBool(_ptKey(KeyPrefix.externalTokenExists, _token))
        ) {
            revert TokenNotSet();
        }

        uint256 unallocated = getTotalDistAmount(_token);
        if (unallocated == 0) {
            revert NothingToDistribute();
        }

        // only take commission if a recipient (treasury) is set — otherwise the
        // transfer to address(0) would revert (ERC20) or burn (native).
        address treasury = getTreasuryAddress();
        uint256 commission = treasury == address(0)
            ? 0
            : unallocated.mul(_distCommissionBps()).div(10000);
        uint256 totalAmount = unallocated.sub(commission);
        if (totalAmount == 0) {
            revert AmountAfterCommissionZero();
        }

        // AUDIT 2026-08 (B-2). Reserve the funds and burn the round id BEFORE
        // the external `snapshot()` call, not after. The participation token is
        // an independent contract; if it can re-enter (a malicious or upgraded
        // token, or one supplied by the pool creator), the old order let the
        // re-entrant call read the SAME unallocated balance — `distribution`
        // had not been bumped yet — and mint a second round backed by the same
        // money, so the two rounds together promise more than the pool holds and
        // the last claimers find an empty contract. With the reserve written
        // first, the re-entrant call sees `unallocated == 0` and reverts.
        uint256 dist = getStateVariableTokenUint256(
            uint256(KeyPrefix.distribution),
            _token
        );
        _S.setUint256(_ptKey(KeyPrefix.distribution, _token), dist.add(totalAmount));

        // allocate round id
        roundId = getStateVariableTokenUint256(
            uint256(KeyPrefix.roundCount),
            _token
        );
        _S.setUint256(_ptKey(KeyPrefix.roundCount, _token), roundId.add(1));

        uint256 nowT = block.timestamp;
        _S.setUint256(_ptKey(KeyPrefix.lastRoundCreatedAt, _token), nowT);

        // snapshot each holder's balance now; claims are computed from this
        // snapshot (not the live balance), so shares transferred after the
        // round cannot be used to re-claim it from a fresh address.
        uint256 snapId = IParticipationSnapshot(getParticipationToken()).snapshot();
        uint256 supply = _payableSupply(snapId);
        if (supply == 0) {
            revert NoParticipationSupply();
        }

        uint256 claimableFrom = nowT.add(_claimDelay());
        uint256 expiresAt = nowT.add(_roundExpiry());

        _S.setUint256(_rKey(KeyPrefix.roundTotalAmount, _token, roundId), totalAmount);
        _S.setUint256(_rKey(KeyPrefix.roundSupplySnapshot, _token, roundId), supply);
        _S.setUint256(_rKey(KeyPrefix.roundSnapshotId, _token, roundId), snapId);
        _S.setUint256(_rKey(KeyPrefix.roundCreatedAt, _token, roundId), nowT);
        _S.setUint256(_rKey(KeyPrefix.roundClaimableFrom, _token, roundId), claimableFrom);
        _S.setUint256(_rKey(KeyPrefix.roundExpiresAt, _token, roundId), expiresAt);

        // pay commission to treasury (state already set: reentrancy-safe)
        if (commission > 0) {
            _transferOut(_token, treasury, commission);
        }

        emit DistributionRoundCreated(
            _token,
            roundId,
            totalAmount,
            supply,
            commission,
            claimableFrom,
            expiresAt
        );
    }

    /**
     * create a new distribution round for `_token`. O(1): snapshots the
     * unallocated balance and participation-token supply; no per-holder loop.
     *
     * AUDIT 2026-08 (B-1). This used to carry {distributePermissions}, which
     * only checks the caller on Reward pools — on Treasury and Payroll pools
     * ANYONE could create a round. Harmless under V1's push model, where the
     * caller changed nothing but the timing, but decisive under V2: the caller
     * chooses the instant the participation-token snapshot is taken, and the
     * snapshot decides who gets paid and how much. It also hands out a free
     * denial of service — a stranger creates a dust round the moment funds
     * arrive, and the time-gate then blocks the real distribution for the whole
     * `minInterval` (12 h by default), repeatable forever.
     *
     * Owner-only by default for every pool type. A pool that genuinely wants
     * anyone to be able to trigger it (a keeper, a cron, a DAO) opts in
     * explicitly through {setPublicDistribution}.
     */
    function createDistribution(
        address _token
    ) external returns (uint256 roundId) {
        if (
            msg.sender != owner() &&
            !_S.getBool(_pKey(KeyPrefix.publicDistribution))
        ) {
            revert NotAuthorizedToDistribute();
        }
        if (!_canCreateDistribution(_token)) {
            revert DistributionTooSoon();
        }
        return _doCreateDistribution(_token);
    }

    /**
     * Owner opt-in to permissionless {createDistribution}. Off by default.
     */
    function setPublicDistribution(bool _enabled) external onlyOwner {
        _S.setBool(_pKey(KeyPrefix.publicDistribution), _enabled);
    }

    function isPublicDistribution() external view returns (bool) {
        return _S.getBool(_pKey(KeyPrefix.publicDistribution));
    }

    //******************************* */
    // claim (O(1) per user)

    function _roundExists(
        address _token,
        uint256 _roundId
    ) internal view returns (bool) {
        return
            _roundId <
            getStateVariableTokenUint256(uint256(KeyPrefix.roundCount), _token);
    }

    function _computeClaim(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) internal view returns (uint256) {
        uint256 supply = _S.getUint256(
            _rKey(KeyPrefix.roundSupplySnapshot, _token, _roundId)
        );
        if (supply == 0) {
            return 0;
        }
        // balance AT the round's snapshot — not the live balance — so transfers
        // after the round cannot enable re-claims from fresh addresses.
        uint256 snapId = _S.getUint256(
            _rKey(KeyPrefix.roundSnapshotId, _token, _roundId)
        );
        uint256 bal = IParticipationSnapshot(getParticipationToken())
            .balanceOfAt(_shareholder, snapId);
        // 3.1: a venue was left out of the supply (venues are permanent), so it
        // claims nothing; its part already went to the other holders.
        if (_tokenView(0xc44d6c54, uint256(uint160(_shareholder))) != 0) { // isVenue(address)
            return 0;
        }
        uint256 totalAmount = _S.getUint256(
            _rKey(KeyPrefix.roundTotalAmount, _token, _roundId)
        );
        return totalAmount.mul(bal).div(supply);
    }

    /// 3.1: shares held by market venues (PermissionedParticipationToken) are
    /// not paid, so they are not in the denominator either.
    function _payableSupply(uint256 _snapId) internal view returns (uint256 supply) {
        supply = IParticipationSnapshot(getParticipationToken()).totalSupplyAt(_snapId);
        uint256 v = _tokenView(0x67c70b2e, _snapId); // venueBalanceAt(uint256)
        supply = v < supply ? supply - v : 0;
    }

    /// Optional one-word view on the participation token; 0 when it does not
    /// implement it (plain ParticipationToken), so older tokens behave as 3.0.
    function _tokenView(bytes4 _sel, uint256 _arg) internal view returns (uint256 r) {
        address t = getParticipationToken();
        assembly {
            mstore(0x00, _sel)
            mstore(0x04, _arg)
            if and(staticcall(gas(), t, 0x00, 0x24, 0x00, 0x20), eq(returndatasize(), 0x20)) {
                r := mload(0x00)
            }
        }
    }

    function _isClaimable(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) internal view returns (bool) {
        if (!_roundExists(_token, _roundId)) {
            return false;
        }
        if (_S.getBool(_rcKey(KeyPrefix.roundClaimed, _token, _roundId, _shareholder))) {
            return false;
        }
        uint256 nowT = block.timestamp;
        if (nowT < _S.getUint256(_rKey(KeyPrefix.roundClaimableFrom, _token, _roundId))) {
            return false;
        }
        if (nowT > _S.getUint256(_rKey(KeyPrefix.roundExpiresAt, _token, _roundId))) {
            return false;
        }
        return _computeClaim(_shareholder, _token, _roundId) > 0;
    }

    /**
     * internal claim effects + transfer. Caller guarantees eligibility.
     */
    function _doClaim(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) internal returns (uint256 amount) {
        // amount is computed from the round's per-holder snapshot, so the sum
        // of all holders' claims can never exceed round.totalAmount and a fresh
        // address (0 balance at snapshot) claims 0 — no over-claim possible.
        amount = _computeClaim(_shareholder, _token, _roundId);

        // effects before interaction (reentrancy-safe)
        _S.setBool(
            _rcKey(KeyPrefix.roundClaimed, _token, _roundId, _shareholder),
            true
        );
        uint256 claimed = _S.getUint256(
            _rKey(KeyPrefix.roundTotalClaimed, _token, _roundId)
        );
        _S.setUint256(
            _rKey(KeyPrefix.roundTotalClaimed, _token, _roundId),
            claimed.add(amount)
        );
        uint256 dist = getStateVariableTokenUint256(
            uint256(KeyPrefix.distribution),
            _token
        );
        _S.setUint256(_ptKey(KeyPrefix.distribution, _token), dist.sub(amount));

        _transferOut(_token, _shareholder, amount);
        emit Claimed(_token, _roundId, _shareholder, amount);
    }

    /**
     * claim `_shareholder`'s pro-rata share of a round. Permissionless: anyone
     * may trigger it, funds always go to `_shareholder`. Reverts if ineligible.
     */
    function claim(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) public returns (uint256) {
        if (!_roundExists(_token, _roundId)) {
            revert RoundNotFound();
        }
        if (_S.getBool(_rcKey(KeyPrefix.roundClaimed, _token, _roundId, _shareholder))) {
            revert AlreadyClaimed();
        }
        if (
            block.timestamp <
            _S.getUint256(_rKey(KeyPrefix.roundClaimableFrom, _token, _roundId))
        ) {
            revert ClaimWindowNotOpen();
        }
        if (
            block.timestamp >
            _S.getUint256(_rKey(KeyPrefix.roundExpiresAt, _token, _roundId))
        ) {
            revert RoundExpired();
        }
        if (_computeClaim(_shareholder, _token, _roundId) == 0) {
            revert NothingToClaim();
        }
        return _doClaim(_shareholder, _token, _roundId);
    }

    /**
     * claim multiple rounds for `_token` in one tx. Ineligible rounds (already
     * claimed, not open, expired, zero amount) are SKIPPED, so one stale id
     * cannot block the batch. Bounded by the caller-supplied `_roundIds`.
     */
    function claimBatch(
        address _shareholder,
        address _token,
        uint256[] calldata _roundIds
    ) external returns (uint256 totalClaimed) {
        for (uint256 i = 0; i < _roundIds.length; i++) {
            if (_isClaimable(_shareholder, _token, _roundIds[i])) {
                totalClaimed = totalClaimed.add(
                    _doClaim(_shareholder, _token, _roundIds[i])
                );
            }
        }
        if (totalClaimed == 0) {
            revert NothingClaimed();
        }
    }

    //******************************* */
    // reclaim expired round (admin)

    function reclaimExpiredRound(
        address _token,
        uint256 _roundId
    ) external isAdmin returns (uint256 remainder) {
        if (!_roundExists(_token, _roundId)) {
            revert RoundNotFound();
        }
        if (
            block.timestamp <=
            _S.getUint256(_rKey(KeyPrefix.roundExpiresAt, _token, _roundId))
        ) {
            revert RoundNotExpired();
        }
        if (_S.getBool(_rKey(KeyPrefix.roundReclaimed, _token, _roundId))) {
            revert AlreadyReclaimed();
        }

        uint256 totalAmount = _S.getUint256(
            _rKey(KeyPrefix.roundTotalAmount, _token, _roundId)
        );
        uint256 claimed = _S.getUint256(
            _rKey(KeyPrefix.roundTotalClaimed, _token, _roundId)
        );
        remainder = totalAmount.sub(claimed);
        if (remainder == 0) {
            revert NothingToReclaim();
        }

        // effects
        _S.setBool(_rKey(KeyPrefix.roundReclaimed, _token, _roundId), true);
        uint256 dist = getStateVariableTokenUint256(
            uint256(KeyPrefix.distribution),
            _token
        );
        _S.setUint256(_ptKey(KeyPrefix.distribution, _token), dist.sub(remainder));

        // unclaimed funds go back to the pool owner
        _transferOut(_token, owner(), remainder);
        emit RoundReclaimed(_token, _roundId, remainder);
    }

    //******************************* */
    // distribution config

    /**
     * AUDIT 2026-08 (B-3). The only bound used to be `claimDelay < expiry`, so
     * the owner could set `delay = 0, expiry = 1` and leave holders a ONE SECOND
     * window to claim; every future round then expires immediately and
     * {reclaimExpiredRound} forwards the whole unclaimed remainder to the owner.
     * That is a rug with no code change and no warning. A round must now stay
     * claimable for at least MIN_CLAIM_WINDOW, which matches the 30-day floor
     * enforced by the Stellar splitter.
     */
    function setDistributionConfig(
        uint256 _minIntervalSeconds,
        uint256 _claimDelaySeconds,
        uint256 _roundExpirySeconds
    ) external onlyOwner {
        if (
            _roundExpirySeconds == 0 ||
            _claimDelaySeconds >= _roundExpirySeconds ||
            _roundExpirySeconds - _claimDelaySeconds < MIN_CLAIM_WINDOW
        ) {
            revert ExpiryMustBePositive();
        }
        _S.setUint256(_pKey(KeyPrefix.minIntervalSeconds), _minIntervalSeconds);
        _S.setUint256(_pKey(KeyPrefix.claimDelaySeconds), _claimDelaySeconds);
        _S.setUint256(_pKey(KeyPrefix.roundExpirySeconds), _roundExpirySeconds);
        _S.setBool(_pKey(KeyPrefix.distConfigSet), true);
        emit DistributionConfigUpdated(
            _minIntervalSeconds,
            _claimDelaySeconds,
            _roundExpirySeconds
        );
    }

    /**
     * update the distribution commission. Only the current commission
     * recipient (the treasury address) may change it — not the pool owner.
     */
    function setDistributionCommission(uint256 _bps) external {
        if (msg.sender != getTreasuryAddress()) {
            revert OnlyCommissionRecipient();
        }
        if (_bps > MAX_COMMISSION_BPS) {
            revert CommissionTooHigh();
        }
        _S.setUint256(_pKey(KeyPrefix.distCommissionBps), _bps);
        _S.setBool(_pKey(KeyPrefix.distCommissionSet), true);
        emit DistributionCommissionUpdated(msg.sender, _bps);
    }

    // NOTE: auto-scheduling is handled OFF-CHAIN. The backend / PM2 EVM-sync
    // poller calls `createDistribution` on a cron, mirroring how Stellar
    // distributions are triggered. Keeping scheduling off-chain keeps the
    // deployed bytecode under the EIP-170 24KB limit. The sched* KeyPrefix
    // entries remain reserved (append-only) for a future on-chain scheduler.

    //******************************* */
    // getters

    function getRoundCount(address _token) external view returns (uint256) {
        return
            getStateVariableTokenUint256(uint256(KeyPrefix.roundCount), _token);
    }

    function getRound(
        address _token,
        uint256 _roundId
    )
        external
        view
        returns (
            uint256 totalAmount,
            uint256 totalSupplySnapshot,
            uint256 createdAt,
            uint256 claimableFrom,
            uint256 expiresAt,
            uint256 totalClaimed,
            bool reclaimed
        )
    {
        if (!_roundExists(_token, _roundId)) {
            revert RoundNotFound();
        }
        totalAmount = _S.getUint256(_rKey(KeyPrefix.roundTotalAmount, _token, _roundId));
        totalSupplySnapshot = _S.getUint256(_rKey(KeyPrefix.roundSupplySnapshot, _token, _roundId));
        createdAt = _S.getUint256(_rKey(KeyPrefix.roundCreatedAt, _token, _roundId));
        claimableFrom = _S.getUint256(_rKey(KeyPrefix.roundClaimableFrom, _token, _roundId));
        expiresAt = _S.getUint256(_rKey(KeyPrefix.roundExpiresAt, _token, _roundId));
        totalClaimed = _S.getUint256(_rKey(KeyPrefix.roundTotalClaimed, _token, _roundId));
        reclaimed = _S.getBool(_rKey(KeyPrefix.roundReclaimed, _token, _roundId));
    }

    /**
     * claimable amount for `_shareholder` in a round (0 if not eligible).
     */
    function getClaimable(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) external view returns (uint256) {
        if (!_isClaimable(_shareholder, _token, _roundId)) {
            return 0;
        }
        return _computeClaim(_shareholder, _token, _roundId);
    }

    function hasClaimed(
        address _shareholder,
        address _token,
        uint256 _roundId
    ) external view returns (bool) {
        return
            _S.getBool(
                _rcKey(KeyPrefix.roundClaimed, _token, _roundId, _shareholder)
            );
    }

    //******************************* */
    // interface read stubs (required by DistributionPoolInterface)

    // legacy interface stub — V2 uses round-based distribution, not the V1
    // schedule fields; returns zeros (use getRound/getRoundCount instead).
    function getDistributionDates(
        address
    )
        external
        pure
        returns (uint256, uint256, uint256, uint256)
    {
        return (0, 0, 0, 0);
    }

    function getDistributionAmounts(
        address token,
        uint256
    )
        external
        view
        returns (uint256 gasCost, uint256 commissionValue, uint256 efectiveValue)
    {
        uint256 total = getTotalDistAmount(token);
        commissionValue = total.mul(_distCommissionBps()).div(10000);
        efectiveValue = total.sub(commissionValue);
        gasCost = 0;
    }
}
