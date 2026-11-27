// SPDX-License-Identifier: BSL-1.0
pragma solidity >=0.8.0 <0.9.0;

/**
 * @title CollateralVault — EVM port of the Stellar `collateral_vault`
 *
 * An operator posts collateral against a pool's distribution calendar. If the
 * calendar is not kept, anyone may seize a slice and hand it to the pool, where
 * it is paid out to the shareholders the operator let down.
 *
 * The terms are the operator's own call and are frozen at deposit:
 *   - `missThreshold` — missed payments per liquidation event
 *   - `eventsTotal`   — how many slices the collateral is cut into (1..3)
 * Liquidation escalates: with a threshold of 3, the slices unlock at 3, 6 and 9
 * missed payments, so an operator who catches up stops losing collateral.
 *
 * ── How this differs from the Stellar vault, and why ──────────────────────
 *
 * 1. **The schedule lives here, not in the pool.** `splitter_v2` keeps an
 *    on-chain `ScheduleConfig`; `DistributionPoolV2` deliberately does not —
 *    scheduling is off-chain, on a backend cron, to stay under the EIP-170
 *    24KB limit. So the pool owner commits the calendar to this vault
 *    ({commitSchedule}), and a deposit freezes a snapshot of it. The guarantee
 *    is the same one Stellar gives: the terms a position is measured against
 *    cannot be rewritten after the collateral is posted. It also means
 *    collateral works with every pool already deployed — no logic upgrade, no
 *    migration.
 *
 * 2. **Compliance is read from the pool's last round.** Stellar reads
 *    `DistributionConfig.last_distribution_time`. Here the equivalent is the
 *    `createdAt` of the newest round for the scheduled token, which every door
 *    that opens a round writes. Same meaning: a distribution happened.
 *
 * 3. **Seizure parks when it cannot pay out.** {pushToPool} always moves the
 *    seized tokens into the pool, then tries to open the round. Soroban carries
 *    the signer's authorisation through a contract call, so the Stellar vault
 *    can open an admin-gated round; on the EVM `msg.sender` at the pool is this
 *    vault, so `createDistribution` only succeeds where the pool opted into
 *    public distribution. When it does not, the money stays in the pool as
 *    unallocated balance and {CollateralParked} says so. That is safe, not a
 *    loose end: a V2 pool's unallocated balance has exactly one exit, a
 *    distribution round — `withdrawToken` pays out V1 per-user allocations
 *    this path never creates, and `reclaimExpiredRound` only returns what an
 *    existing round already reserved. The owner cannot take it back; they can
 *    only pay it to their shareholders, whenever they choose to.
 *
 * ERC20 collateral only. Native ETH is refused: the vault would have to hold
 * and forward value, and the pool's native balance is entangled with prepay and
 * gas accounting.
 */

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// The slice of DistributionPoolV2 this vault talks to.
interface IDistributionPoolV2 {
    function owner() external view returns (address);
    function getRoundCount(address token) external view returns (uint256);
    function getRound(address token, uint256 roundId)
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
        );
    function createDistribution(address token) external returns (uint256 roundId);
}

contract CollateralVault {
    // ========================================================================
    // Types
    // ========================================================================

    /// The calendar a pool's collateral is measured against. Committed by the
    /// pool owner; positions freeze their own copy, so a later edit never moves
    /// the goalposts for collateral already posted.
    struct Schedule {
        address token; // the token the calendar is denominated in
        uint64 firstDistributionTime;
        uint64 intervalSeconds;
        uint32 totalDistributions; // 0 = unlimited
        bool set;
    }

    /// A collateral position, and the promise it backs.
    struct Position {
        address depositor;
        address token;
        /// Everything ever put in, including top-ups. Informational.
        uint256 deposited;
        /// Still backing the promise. The depositor can take this back, on notice.
        uint256 remaining;
        /// Taken from the operator and owed to the pool's shareholders. Never
        /// withdrawable, whatever happens to the pool afterwards.
        uint256 seized;
        uint32 missThreshold;
        uint32 eventsTotal;
        uint32 eventsExecuted;
        // ── frozen schedule terms ──────────────────────────────────────────
        address scheduleToken;
        uint64 firstDistributionTime;
        uint64 intervalSeconds;
        uint32 totalDistributions;
        /// Slots already due when the collateral was posted. The collateral
        /// backs the schedule from here forward; it is not a retroactive fine.
        uint32 slotsDueAtDeposit;
        /// Slots the pool had already paid for at deposit, so that only
        /// payments promised after the deposit are measured.
        uint32 coveredAtDeposit;
        uint64 createdAt;
        /// 0 when no exit is pending.
        uint64 withdrawAnnouncedAt;
        bool exists;
    }

    // ========================================================================
    // Constants
    // ========================================================================

    /// How long a depositor must wait between announcing an exit and taking the
    /// money out. Without it an operator could pull the collateral the moment
    /// before a payment falls due, which would make the whole thing decorative.
    uint64 public constant WITHDRAW_NOTICE_SECONDS = 7 days;

    uint32 public constant MIN_LIQUIDATION_EVENTS = 1;

    /**
     * Gas que `pushToPool` exige tener en mano antes de intentar abrir la
     * ronda. Abrir una en DistributionPoolV2 cuesta ~371k (medido en Base
     * Sepolia); el 63/64 que la EVM reserva al llamado obliga a pedir bastante
     * mas que eso.
     *
     * El motivo real de que esto exista es el `try/catch` de mas abajo. Como el
     * catch hace que la transaccion externa triunfe igual, `eth_estimateGas`
     * busca el gas minimo con el que la llamada "funciona" y aterriza en la
     * rama que aparca — devuelve un limite que jamas alcanza para la ronda. Con
     * este piso, ese minimo pasa a ser uno que si le da, y aparcar vuelve a
     * significar lo unico que deberia significar: que el pool no la acepto.
     */
    uint256 public constant MIN_PUSH_GAS = 600000;
    uint32 public constant MAX_LIQUIDATION_EVENTS = 3;

    // ========================================================================
    // Storage
    // ========================================================================

    address public admin;
    address public pendingAdmin;

    /// Mirrors the accepted-token list managed from admin.dobprotocol.com, but
    /// this on-chain copy is the one that binds a deposit.
    mapping(address => bool) public isTokenAllowed;

    mapping(address => Schedule) public schedules;
    mapping(address => Position) private positions;

    uint256 private _entered;

    // ========================================================================
    // Events
    // ========================================================================

    event AdminSet(address indexed admin);
    event AdminProposed(address indexed newAdmin);
    event TokenAllowed(address indexed token, bool allowed);
    event ScheduleCommitted(
        address indexed pool,
        address indexed token,
        uint64 firstDistributionTime,
        uint64 intervalSeconds,
        uint32 totalDistributions
    );
    event CollateralDeposited(
        address indexed pool,
        address indexed depositor,
        address indexed token,
        uint256 amount,
        uint32 missThreshold,
        uint32 eventsTotal
    );
    event CollateralToppedUp(address indexed pool, address indexed from, uint256 amount);
    event CollateralLiquidated(
        address indexed pool,
        uint256 amount,
        uint32 eventIndex,
        uint32 missed
    );
    event CollateralPushed(
        address indexed pool,
        address indexed token,
        uint256 amount,
        uint256 roundId
    );
    /// Delivered to the pool, but the round could not be opened from here. The
    /// funds are in the pool's unallocated balance; the owner opens the round.
    event CollateralParked(address indexed pool, address indexed token, uint256 amount);
    event WithdrawAnnounced(address indexed pool, uint64 unlockAt);
    event WithdrawCancelled(address indexed pool);
    event CollateralWithdrawn(address indexed pool, address indexed depositor, uint256 amount);

    // ========================================================================
    // Errors
    // ========================================================================

    error Unauthorized();
    error NoPendingAdmin();
    error ZeroAddress();
    error TokenNotAllowed();
    error InvalidAmount();
    error InvalidEventCount();
    error InvalidMissThreshold();
    error PositionExists();
    error PositionNotFound();
    error ScheduleNotUsable();
    error PoolNotSupported();
    error NotLiquidatable();
    error NothingToSeize();
    error AllEventsExecuted();
    error NothingToPush();
    error NotEnoughGasForRound();
    error WithdrawNotAnnounced();
    error WithdrawNoticeActive();
    error PoolInDefault();
    error NothingToWithdraw();
    error TransferFailed();
    error Reentrancy();

    // ========================================================================
    // Modifiers
    // ========================================================================

    modifier onlyAdmin() {
        if (msg.sender != admin) revert Unauthorized();
        _;
    }

    modifier nonReentrant() {
        if (_entered == 1) revert Reentrancy();
        _entered = 1;
        _;
        _entered = 0;
    }

    /// Set in the constructor, not a callable `initialize`. On Stellar the same
    /// vault shipped deployed-but-uninitialized for a few minutes, claimable by
    /// whoever called `initialize` first, because the CLI silently skipped it.
    /// A constructor cannot leave that window open.
    constructor(address _admin) {
        if (_admin == address(0)) revert ZeroAddress();
        admin = _admin;
        emit AdminSet(_admin);
    }

    // ========================================================================
    // Admin — two-step, so a typo cannot orphan the allow-list
    // ========================================================================

    function proposeAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert ZeroAddress();
        pendingAdmin = newAdmin;
        emit AdminProposed(newAdmin);
    }

    function acceptAdmin() external {
        if (pendingAdmin == address(0)) revert NoPendingAdmin();
        if (msg.sender != pendingAdmin) revert Unauthorized();
        admin = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminSet(msg.sender);
    }

    /**
     * Add or remove a token from the accepted-collateral list. De-listing does
     * not disturb positions already backed by that token — it only stops new ones.
     */
    function setTokenAllowed(address token, bool allowed) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        isTokenAllowed[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    // ========================================================================
    // Schedule
    // ========================================================================

    /**
     * Commit the distribution calendar this pool's collateral is measured
     * against. Pool owner only.
     *
     * Editable while it is only a promise; the moment collateral is posted the
     * position keeps its own frozen copy, so changing it here never affects a
     * position that already exists.
     *
     * @param pool                  the DistributionPoolV2 whose calendar this is
     * @param token                 the token the calendar pays in
     * @param firstDistributionTime unix time of the first payment
     * @param intervalSeconds       seconds between payments
     * @param totalDistributions    how many payments (0 = unlimited)
     */
    function commitSchedule(
        address pool,
        address token,
        uint64 firstDistributionTime,
        uint64 intervalSeconds,
        uint32 totalDistributions
    ) external {
        if (token == address(0)) revert ZeroAddress();
        if (intervalSeconds == 0 || firstDistributionTime == 0) revert ScheduleNotUsable();

        // Reverts on anything that is not a V2 pool, and on a V1 pool, which
        // has no rounds to read compliance from.
        try IDistributionPoolV2(pool).owner() returns (address poolOwner) {
            if (msg.sender != poolOwner) revert Unauthorized();
        } catch {
            revert PoolNotSupported();
        }
        try IDistributionPoolV2(pool).getRoundCount(token) returns (uint256) {
            // supported
        } catch {
            revert PoolNotSupported();
        }

        schedules[pool] = Schedule({
            token: token,
            firstDistributionTime: firstDistributionTime,
            intervalSeconds: intervalSeconds,
            totalDistributions: totalDistributions,
            set: true
        });

        emit ScheduleCommitted(
            pool,
            token,
            firstDistributionTime,
            intervalSeconds,
            totalDistributions
        );
    }

    // ========================================================================
    // Posting collateral
    // ========================================================================

    /**
     * Post collateral against a pool's committed calendar.
     *
     * `missThreshold` and `eventsTotal` are the operator's call, and they are
     * public — an investor reads them before deciding the pool is worth
     * entering. What this contract guarantees is that they never change.
     *
     * The caller must have approved `amount` of `token` to this vault.
     */
    function depositCollateral(
        address pool,
        address token,
        uint256 amount,
        uint32 missThreshold,
        uint32 eventsTotal
    ) external nonReentrant {
        if (amount == 0) revert InvalidAmount();
        if (eventsTotal < MIN_LIQUIDATION_EVENTS || eventsTotal > MAX_LIQUIDATION_EVENTS) {
            revert InvalidEventCount();
        }
        if (missThreshold == 0) revert InvalidMissThreshold();
        if (!isTokenAllowed[token]) revert TokenNotAllowed();
        if (positions[pool].exists) revert PositionExists();

        Schedule memory s = schedules[pool];
        if (!s.set || s.intervalSeconds == 0) revert ScheduleNotUsable();

        uint64 nowTs = uint64(block.timestamp);

        // Un calendario ya agotado deja una posicion inerte: las cuotas que
        // quedaron sin pagar antes del deposito no cuentan (eso es deliberado,
        // el colateral no es una multa retroactiva) y ya no vienen mas, asi que
        // `missed` se queda en cero para siempre y nada podria liquidarse
        // jamas. El dinero quedaria inmovilizado haciendo de aval de nada,
        // mientras la ficha del pool lo anuncia como respaldo. Pillado
        // desplegando en Base Sepolia, con un calendario que se consumio entre
        // el `commitSchedule` y el deposito.
        if (
            s.totalDistributions > 0 &&
            slotsDue(s.firstDistributionTime, s.intervalSeconds, s.totalDistributions, nowTs) >=
            s.totalDistributions
        ) revert ScheduleNotUsable();
        uint256 received = _pullTokens(token, msg.sender, amount);

        Position storage p = positions[pool];
        p.depositor = msg.sender;
        p.token = token;
        p.deposited = received;
        p.remaining = received;
        p.seized = 0;
        p.missThreshold = missThreshold;
        p.eventsTotal = eventsTotal;
        p.eventsExecuted = 0;
        p.scheduleToken = s.token;
        p.firstDistributionTime = s.firstDistributionTime;
        p.intervalSeconds = s.intervalSeconds;
        p.totalDistributions = s.totalDistributions;
        p.slotsDueAtDeposit = slotsDue(
            s.firstDistributionTime,
            s.intervalSeconds,
            s.totalDistributions,
            nowTs
        );
        p.coveredAtDeposit = slotsDue(
            s.firstDistributionTime,
            s.intervalSeconds,
            s.totalDistributions,
            _lastDistributionTime(pool, s.token)
        );
        p.createdAt = nowTs;
        p.withdrawAnnouncedAt = 0;
        p.exists = true;

        emit CollateralDeposited(pool, msg.sender, token, received, missThreshold, eventsTotal);
    }

    /**
     * Add to an existing position. Anyone may fund it — raising the cover is
     * never against the shareholders' interest.
     *
     * The extra money spreads across the liquidation events still to come,
     * because a slice is always `remaining / eventsLeft`, never a figure fixed
     * at deposit.
     */
    function topUp(address pool, uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();
        Position storage p = _requirePosition(pool);

        uint256 received = _pullTokens(p.token, msg.sender, amount);
        p.deposited += received;
        p.remaining += received;

        emit CollateralToppedUp(pool, msg.sender, received);
    }

    // ========================================================================
    // Default
    // ========================================================================

    /**
     * Seize one slice of the collateral. **Anyone may call this** — it is not a
     * favour the operator does the shareholders.
     *
     * Seizing and paying out are two calls on purpose. The pool owner is also
     * the party in default, and they can leave their own pool unable to accept
     * a distribution. If seizure depended on the payout succeeding, that would
     * be a way to keep the collateral. It does not: once seized, the money has
     * left the operator's reach for good, and {pushToPool} can be retried by
     * anyone, forever.
     */
    function liquidate(address pool) external nonReentrant returns (uint256 slice) {
        Position storage p = _requirePosition(pool);

        if (p.eventsExecuted >= p.eventsTotal) revert AllEventsExecuted();

        uint32 missed = _missed(pool, p);
        uint32 eventIndex = p.eventsExecuted + 1;
        if (uint256(missed) < missesRequired(p.missThreshold, eventIndex)) {
            revert NotLiquidatable();
        }

        slice = _nextSlice(p);
        if (slice == 0) revert NothingToSeize();

        p.remaining -= slice;
        p.seized += slice;
        p.eventsExecuted = eventIndex;
        // An exit in flight is off the table: the pool is in default.
        p.withdrawAnnouncedAt = 0;

        emit CollateralLiquidated(pool, slice, eventIndex, missed);
    }

    /**
     * Hand every seized token to the pool. Permissionless.
     *
     * The transfer always happens; opening the round is best-effort, because
     * `createDistribution` is owner-gated unless the pool opted into public
     * distribution, and this vault is never the owner. On failure the funds sit
     * in the pool's unallocated balance, where the only way out is a
     * distribution round — see the note at the top of this file.
     *
     * @return roundId the round opened, or 0 when the collateral was parked
     * @return opened  whether the round was opened here
     */
    function pushToPool(address pool) external nonReentrant returns (uint256 roundId, bool opened) {
        Position storage p = _requirePosition(pool);

        uint256 amount = p.seized;
        if (amount == 0) revert NothingToPush();

        address token = p.token;
        p.seized = 0;
        _safeTransfer(token, pool, amount);

        // Antes de intentarlo, no despues: si se aparca por falta de gas nadie
        // se entera, porque aparcar es un final valido.
        if (gasleft() < MIN_PUSH_GAS) revert NotEnoughGasForRound();

        try IDistributionPoolV2(pool).createDistribution(token) returns (uint256 id) {
            emit CollateralPushed(pool, token, amount, id);
            return (id, true);
        } catch {
            // Reasons this lands here, all recoverable by the pool owner: the
            // pool is owner-gated (the usual case), the token is not registered
            // as an external token yet, or the round time-gate has not elapsed.
            emit CollateralParked(pool, token, amount);
            return (0, false);
        }
    }

    // ========================================================================
    // Exit
    // ========================================================================

    /**
     * Start the clock on taking the collateral back.
     *
     * Announced rather than immediate so the exit is visible before it happens.
     * Collateral that can vanish the day before a payment falls due is not
     * collateral, and shareholders get a week to see it leaving.
     */
    function announceWithdraw(address pool) external returns (uint64 unlockAt) {
        Position storage p = _requirePosition(pool);
        if (msg.sender != p.depositor) revert Unauthorized();
        if (p.remaining == 0) revert NothingToWithdraw();
        if (_missed(pool, p) >= p.missThreshold) revert PoolInDefault();

        uint64 nowTs = uint64(block.timestamp);
        p.withdrawAnnouncedAt = nowTs;
        unlockAt = nowTs + WITHDRAW_NOTICE_SECONDS;

        emit WithdrawAnnounced(pool, unlockAt);
    }

    /**
     * Take the collateral back, once the notice has run and the pool is current.
     *
     * Only `remaining` ever leaves this way. Anything already seized belongs to
     * the shareholders and stays put until it is pushed into the pool.
     */
    function withdrawCollateral(address pool) external nonReentrant returns (uint256 amount) {
        Position storage p = _requirePosition(pool);
        if (msg.sender != p.depositor) revert Unauthorized();
        if (p.withdrawAnnouncedAt == 0) revert WithdrawNotAnnounced();
        if (block.timestamp < uint256(p.withdrawAnnouncedAt) + WITHDRAW_NOTICE_SECONDS) {
            revert WithdrawNoticeActive();
        }
        // Re-checked at execution, not only at announcement: a payment can fall
        // due during the notice period, and that is exactly when it is needed.
        if (_missed(pool, p) >= p.missThreshold) revert PoolInDefault();

        amount = p.remaining;
        if (amount == 0) revert NothingToWithdraw();

        address token = p.token;
        address depositor = p.depositor;
        uint256 stillSeized = p.seized;

        p.remaining = 0;
        p.withdrawAnnouncedAt = 0;
        if (stillSeized == 0) {
            delete positions[pool];
        }

        _safeTransfer(token, depositor, amount);
        emit CollateralWithdrawn(pool, depositor, amount);
    }

    /// Call off a pending exit.
    function cancelWithdraw(address pool) external {
        Position storage p = _requirePosition(pool);
        if (msg.sender != p.depositor) revert Unauthorized();
        p.withdrawAnnouncedAt = 0;
        emit WithdrawCancelled(pool);
    }

    // ========================================================================
    // Reads
    // ========================================================================

    function getPosition(address pool) external view returns (Position memory) {
        return positions[pool];
    }

    function hasPosition(address pool) external view returns (bool) {
        return positions[pool].exists;
    }

    /// Payments promised since the collateral was posted that were not made.
    function getMissed(address pool) external view returns (uint32) {
        Position storage p = _requirePositionView(pool);
        return _missed(pool, p);
    }

    function isLiquidatable(address pool) external view returns (bool) {
        Position storage p = positions[pool];
        if (!p.exists) return false;
        if (p.eventsExecuted >= p.eventsTotal || p.remaining == 0) return false;
        return uint256(_missed(pool, p)) >= missesRequired(p.missThreshold, p.eventsExecuted + 1);
    }

    /// What the next liquidation would seize, at today's balance.
    function getNextSlice(address pool) external view returns (uint256) {
        Position storage p = _requirePositionView(pool);
        return _nextSlice(p);
    }

    /// Missed payments still needed before the next slice unlocks. 0 means now.
    function getMissesUntilNext(address pool) external view returns (uint32) {
        Position storage p = _requirePositionView(pool);
        if (p.eventsExecuted >= p.eventsTotal) return 0;
        uint256 needed = missesRequired(p.missThreshold, p.eventsExecuted + 1);
        uint256 missed = uint256(_missed(pool, p));
        return missed >= needed ? 0 : uint32(needed - missed);
    }

    /// The `createdAt` of the newest round for the pool's scheduled token.
    function lastDistributionTime(address pool) external view returns (uint64) {
        Schedule memory s = schedules[pool];
        if (!s.set) return 0;
        return _lastDistributionTime(pool, s.token);
    }

    // ========================================================================
    // Schedule maths — pure, and identical to the Stellar contract
    // ========================================================================

    /**
     * How many slots have fallen due by `nowTs`, counting the first one at
     * `first`. Capped at `total` when the schedule is finite (0 = unlimited).
     */
    function slotsDue(
        uint64 first,
        uint64 interval,
        uint32 total,
        uint64 nowTs
    ) public pure returns (uint32) {
        if (interval == 0 || nowTs < first) return 0;
        uint256 n = (uint256(nowTs) - uint256(first)) / uint256(interval) + 1;
        if (n > type(uint32).max) n = type(uint32).max;
        if (total > 0 && n > total) return total;
        return uint32(n);
    }

    /**
     * Misses required to unlock liquidation event `eventIndex` (1-based).
     *
     * Escalating, not all-or-nothing: with `missThreshold = 3` and three events
     * the slices unlock at 3, 6 and 9 missed payments.
     */
    function missesRequired(uint32 missThreshold, uint32 eventIndex) public pure returns (uint256) {
        return uint256(missThreshold) * uint256(eventIndex);
    }

    // ========================================================================
    // Internals
    // ========================================================================

    function _requirePosition(address pool) private view returns (Position storage p) {
        p = positions[pool];
        if (!p.exists) revert PositionNotFound();
    }

    function _requirePositionView(address pool) private view returns (Position storage p) {
        p = positions[pool];
        if (!p.exists) revert PositionNotFound();
    }

    /**
     * Slots the pool has actually paid for, derived from the newest round it
     * opened. Any round counts, whichever door opened it — the contract cannot
     * know what was *owed*, only that a distribution happened. That is the same
     * latitude the calendar itself gives, and it is the operator's own
     * shareholders who see the amount.
     */
    function _lastDistributionTime(address pool, address token) private view returns (uint64) {
        try IDistributionPoolV2(pool).getRoundCount(token) returns (uint256 count) {
            if (count == 0) return 0;
            try IDistributionPoolV2(pool).getRound(token, count - 1) returns (
                uint256,
                uint256,
                uint256 createdAt,
                uint256,
                uint256,
                uint256,
                bool
            ) {
                return createdAt > type(uint64).max ? type(uint64).max : uint64(createdAt);
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    /// Payments promised since the collateral was posted, minus payments made.
    function _missed(address pool, Position storage p) private view returns (uint32) {
        uint32 dueNow = slotsDue(
            p.firstDistributionTime,
            p.intervalSeconds,
            p.totalDistributions,
            uint64(block.timestamp)
        );
        uint32 coveredLive = slotsDue(
            p.firstDistributionTime,
            p.intervalSeconds,
            p.totalDistributions,
            _lastDistributionTime(pool, p.scheduleToken)
        );
        uint32 dueSince = dueNow > p.slotsDueAtDeposit ? dueNow - p.slotsDueAtDeposit : 0;
        uint32 doneSince = coveredLive > p.coveredAtDeposit ? coveredLive - p.coveredAtDeposit : 0;
        return dueSince > doneSince ? dueSince - doneSince : 0;
    }

    /**
     * Size of the next slice: what is left, split across the events still to
     * come. Deriving it instead of storing it means top-ups spread evenly and
     * the last event always empties the position — no dust left behind.
     */
    function _nextSlice(Position storage p) private view returns (uint256) {
        uint32 eventsLeft = p.eventsTotal - p.eventsExecuted;
        if (eventsLeft == 0 || p.remaining == 0) return 0;
        return p.remaining / uint256(eventsLeft);
    }

    /// Credits what actually arrived, so a fee-on-transfer token cannot leave
    /// the vault promising more cover than it holds.
    function _pullTokens(address token, address from, uint256 amount) private returns (uint256) {
        uint256 before = IERC20(token).balanceOf(address(this));
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), amount)
        );
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
        uint256 received = IERC20(token).balanceOf(address(this)) - before;
        if (received == 0) revert InvalidAmount();
        return received;
    }

    function _safeTransfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory ret) = token.call(
            abi.encodeWithSelector(IERC20.transfer.selector, to, amount)
        );
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}
