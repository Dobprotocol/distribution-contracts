// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "./ParticipationToken.sol";

interface IOwned {
    function owner() external view returns (address);
}

/**
 * @title PermissionedParticipationToken
 * @notice Participation token for a pool with permissioned trades: shares can
 * only be RECEIVED by an approved wallet, and the rules of the regime the
 * issuer declared travel inside the token.
 *
 * The rules are in the token, not in the marketplace, so they cover DobSale,
 * TokenSaleMarket, any other venue and a plain wallet-to-wallet transfer. Those
 * sale contracts move the shares in the same transaction as the payment, so a
 * refusal here reverts the whole purchase and nobody loses money.
 *
 * Roles:
 *  - manager: the issuer (the pool creator). Names distributors, approves and
 *    removes anyone.
 *  - distributor: sells for the issuer. Approves its own clients and can only
 *    touch the approvals it gave; they stop counting when it is disabled. The
 *    manager counts as one. What a distributor receives starts no lockup.
 *  - venue: a market contract that holds shares for others (a Uniswap v4
 *    permissions adapter, an AMM pool, an order book). The one declared
 *    exception to maxHolders: it does not count as a holder, and its balance
 *    is left out of the payouts (see venueBalanceAt), because a contract with
 *    no way to move the money out would keep it forever. Added by the manager
 *    only, with an event, and permanent once set.
 *  - everybody else is an investor.
 *
 * Approval is checked on the recipient only. A removed or expired wallet cannot
 * get more shares (not even minted), but can still sell to an approved one and
 * keeps its payouts: removing somebody must not be a way to trap or confiscate
 * their position.
 *
 * What the contract guarantees after creation:
 *  - regime, lockup and maxHolders cannot be changed by anyone;
 *  - every wallet holding shares counts for maxHolders, the issuer and its
 *    distributors included; only venues are left out;
 *  - a lot, once created, stays locked until its date, whatever role the wallet
 *    gets later.
 * What it does not: the manager decides who is a distributor or a venue, and
 * shares sent to a distributor or bought from a venue added with relocks =
 * false start no lockup. The issuer is trusted with those roles.
 *
 * Deployed by PermissionedTokenFactory and handed to PoolMaster as an existing
 * participation token, so neither PoolMaster nor the pool logic changes.
 */
contract PermissionedParticipationToken is ParticipationToken {
    struct Rules {
        bytes32 regime;     // id declared by the issuer, e.g. "us_reg_d_506c"; 0 = none
        uint64 lockup;      // seconds an investor must wait to resell what the issuer sold it
        uint32 maxHolders;  // investors holding at the same time; 0 = no limit
    }

    struct WalletApproval {
        uint64 until;       // last second it is valid; 0 = not approved
        address by;
    }

    struct Lot {
        uint192 amount;
        uint64 unlockAt;
    }

    uint64 public constant NO_EXPIRY = type(uint64).max;
    uint64 public constant MAX_LOCKUP = 5 * 365 days;
    /// Bounded so venueBalanceAt stays cheap inside createDistribution.
    uint256 public constant MAX_VENUES = 8;
    uint256 public constant MAX_APPROVALS_PER_CALL = 50;

    address public immutable poolMaster;
    address public manager;
    address public pendingManager;

    Rules public rules;
    uint256 public holderCount;
    mapping(address => WalletApproval) public approvals;
    mapping(address => bool) public isDistributor;
    mapping(address => Lot[]) private _lots;
    mapping(address => bool) public isVenue;
    /// Whether shares bought from this venue start a new lockup. Fixed when the
    /// venue is added, so it cannot be loosened after investors bought there.
    mapping(address => bool) public venueRelocks;
    address[] public venues;
    /// Every wallet that has been the manager. Their approvals stay valid after
    /// a manager transfer: they were the issuer's decisions.
    mapping(address => bool) public wasManager;

    event ApprovalSet(address indexed account, uint64 until, address indexed by);
    event DistributorSet(address indexed account, bool enabled);
    event ManagerTransferStarted(address indexed from, address indexed to);
    event ManagerTransferred(address indexed from, address indexed to);
    event VenueAdded(address indexed venue, bool relocks);

    error NotManager();
    error NotDistributor();
    error NotYourApproval(address account);
    error InvalidRules();
    error RecipientNotAllowed(address account);
    error SharesLocked(address account, uint256 available);
    error TooManyHolders();
    error InvalidVenue(address account);
    error HolderCountDesync();
    error InvalidApproval();

    modifier onlyManager() {
        if (msg.sender != manager) revert NotManager();
        _;
    }

    constructor(address _manager, address _poolMaster, Rules memory _rules)
        ParticipationToken("Dob Participation Token", "PPT")
    {
        if (_rules.lockup > MAX_LOCKUP) revert InvalidRules();
        manager = _manager;
        wasManager[_manager] = true;
        poolMaster = _poolMaster;
        rules = _rules;
        _setDistributor(_manager, true);
    }

    /// Approved, not expired, and by somebody who still may approve: disabling a
    /// distributor voids everything it approved without walking a list.
    function isAllowed(address account) public view returns (bool) {
        WalletApproval storage a = approvals[account];
        return a.until >= block.timestamp && _canApprove(a.by);
    }

    function _canApprove(address by) internal view returns (bool) {
        return isDistributor[by] || wasManager[by];
    }

    /// Shares of `account` that cannot leave it yet. Roles do not free a lot.
    function lockedOf(address account) public view returns (uint256 locked) {
        Lot[] storage lots = _lots[account];
        // The lockup is the same for every lot, so they are ordered by date.
        for (uint256 i = lots.length; i > 0 && lots[i - 1].unlockAt > block.timestamp; i--) {
            locked += lots[i - 1].amount;
        }
    }

    /// `until` = 0 removes, NO_EXPIRY never expires; a date in the past reverts
    /// (`until == now` is valid for this second). At most 50 wallets per call.
    function setApproval(address[] calldata accounts, uint64 until) external {
        if (!isDistributor[msg.sender]) revert NotDistributor();
        if (accounts.length > MAX_APPROVALS_PER_CALL) revert InvalidApproval();
        if (until != 0 && until < block.timestamp) revert InvalidApproval();
        for (uint256 i = 0; i < accounts.length; i++) {
            // A distributor must not undo what the issuer or another one decided.
            if (msg.sender != manager) {
                address by = approvals[accounts[i]].by;
                // What a disabled distributor approved is void, anyone may redo it.
                if (by != address(0) && by != msg.sender && _canApprove(by)) revert NotYourApproval(accounts[i]);
            }
            _setApproval(accounts[i], until, msg.sender);
        }
    }

    function setDistributor(address account, bool enabled) external onlyManager {
        if (account == manager) revert NotManager();
        if (isVenue[account]) revert InvalidVenue(account);
        _setDistributor(account, enabled);
    }

    /**
     * Registers a market contract as a venue. It must be a contract (an EOA
     * venue would let the issuer sell outside the lockup) and cannot be a
     * distributor. There is no way back: a venue that stopped being one could
     * claim payouts its balance was never counted for.
     *
     * `relocks` = false (the usual choice): an investor buying from the venue
     * gets no new lockup, it is a resale between investors that goes through a
     * market. true: every purchase there is locked like a primary sale.
     */
    function addVenue(address account, bool relocks) external onlyManager {
        if (
            account.code.length == 0 ||
            isVenue[account] ||
            isDistributor[account] ||
            lockedOf(account) > 0 || // a venue moves without the lockup check
            venues.length >= MAX_VENUES
        ) revert InvalidVenue(account);
        isVenue[account] = true;
        venueRelocks[account] = relocks;
        venues.push(account);
        if (balanceOf(account) > 0) _decHolders();
        _setApproval(account, NO_EXPIRY, manager);
        emit VenueAdded(account, relocks);
    }

    function venueCount() external view returns (uint256) {
        return venues.length;
    }

    /**
     * Shares held by venues at `snapshotId`. DistributionPoolV2 (3.1+) takes
     * them out of the round's supply and pays venues nothing, so their part
     * goes to the investors instead of getting stuck in a contract that cannot
     * forward it. Venues added after the snapshot are counted too: callers use
     * it in the same transaction that takes the snapshot.
     */
    function venueBalanceAt(uint256 snapshotId) external view returns (uint256 total) {
        for (uint256 i = 0; i < venues.length; i++) {
            total += balanceOfAt(venues[i], snapshotId);
        }
    }

    /// Two steps, so the token cannot be handed to an address nobody controls.
    function transferManager(address to) external onlyManager {
        pendingManager = to;
        emit ManagerTransferStarted(msg.sender, to);
    }

    function acceptManager() external {
        if (msg.sender != pendingManager) revert NotManager();
        address previous = manager;
        manager = msg.sender;
        pendingManager = address(0);
        wasManager[msg.sender] = true;
        if (previous != msg.sender) _setDistributor(previous, false);
        _setDistributor(msg.sender, true);
        emit ManagerTransferred(previous, msg.sender);
    }

    /**
     * PoolMaster calls this on every pool it creates over an existing token, and
     * anyone can ask it to create one over ours. Only the manager's own pools
     * may take snapshots (see B-5 in ParticipationToken for why that matters).
     */
    function authorizeSnapshotter(address pool) external override {
        if (msg.sender != poolMaster) revert NotDeployer();
        if (IOwned(pool).owner() != manager) revert NotManager();
        snapshotter[pool] = true;
    }

    /// The count can only drift if an invariant broke; never wrap or underflow-panic.
    function _decHolders() internal {
        if (holderCount == 0) revert HolderCountDesync();
        unchecked { holderCount--; }
    }

    function _setApproval(address account, uint64 until, address by) internal {
        approvals[account] = WalletApproval(until, by);
        emit ApprovalSet(account, until, by);
    }

    /// The role changes what the wallet may approve and whether receiving
    /// starts a lockup. It does not change holderCount (distributors count like
    /// anybody else), so disabling one can never push it over maxHolders, and it
    /// does not free lots the wallet already had.
    function _setDistributor(address account, bool enabled) internal {
        if (isDistributor[account] != enabled) {
            isDistributor[account] = enabled;
            emit DistributorSet(account, enabled);
        }
        if (enabled) _setApproval(account, NO_EXPIRY, manager);
    }

    /**
     * Minting happens with a cap table the manager signed, so those wallets are
     * approved by it. What an investor receives from the issuer's side (mint or
     * distributor) is locked; a resale between investors is not locked again.
     */
    function _beforeTokenTransfer(
        address from,
        address to,
        uint256 amount
    ) internal virtual override {
        bool burning = to == address(0);
        if (!burning && !isAllowed(to)) {
            // A mint approves a wallet that never had an approval; one that was
            // removed or expired stays out, as in a transfer.
            if (from != address(0) || approvals[to].by != address(0)) revert RecipientNotAllowed(to);
            _setApproval(to, NO_EXPIRY, manager);
        }

        if (amount > 0 && from != to) {
            if (from != address(0) && !isVenue[from]) {
                uint256 balance = balanceOf(from);
                uint256 available = balance - lockedOf(from);
                // Above the balance, ERC20 gives its own error.
                if (amount > available && amount <= balance) revert SharesLocked(from, available);
                if (amount == balance) _decHolders();
            }
            if (!burning && !isVenue[to]) {
                if (balanceOf(to) == 0) {
                    holderCount++;
                    if (rules.maxHolders != 0 && holderCount > rules.maxHolders) revert TooManyHolders();
                }
                // From the issuer's side (mint or distributor) it is locked; from
                // a venue only if the issuer asked for it when adding the venue.
                // A distributor receiving starts no lot.
                bool fromIssuerSide = from == address(0) || isDistributor[from] || (isVenue[from] && venueRelocks[from]);
                if (fromIssuerSide && rules.lockup != 0 && !isDistributor[to]) {
                    _addLot(to, amount);
                }
            }
        }
        super._beforeTokenTransfer(from, to, amount);
    }

    /// Rounded up to a day, so many purchases do not make many lots.
    function _addLot(address account, uint256 amount) private {
        uint64 unlockAt = uint64(((block.timestamp + rules.lockup + 1 days - 1) / 1 days) * 1 days);
        Lot[] storage lots = _lots[account];
        uint256 n = lots.length;
        if (n > 0 && lots[n - 1].unlockAt == unlockAt) {
            lots[n - 1].amount += uint192(amount);
        } else {
            lots.push(Lot(uint192(amount), unlockAt));
        }
    }
}
