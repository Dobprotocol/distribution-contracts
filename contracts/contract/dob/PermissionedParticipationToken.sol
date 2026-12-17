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
 *    touch the approvals it gave. The manager counts as one.
 *  - everybody else is an investor.
 *
 * Approval is checked on the recipient only. A removed or expired wallet cannot
 * get more shares, but can still sell to an approved one and keeps its payouts:
 * removing somebody must not be a way to trap or confiscate their position.
 *
 * Rules are fixed at creation, so nobody can loosen them after the sale.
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

    address public immutable poolMaster;
    address public manager;
    address public pendingManager;

    Rules public rules;
    uint256 public holderCount;
    mapping(address => WalletApproval) public approvals;
    mapping(address => bool) public isDistributor;
    mapping(address => Lot[]) private _lots;

    event ApprovalSet(address indexed account, uint64 until, address indexed by);
    event DistributorSet(address indexed account, bool enabled);
    event ManagerTransferStarted(address indexed from, address indexed to);
    event ManagerTransferred(address indexed from, address indexed to);

    error NotManager();
    error NotDistributor();
    error NotYourApproval(address account);
    error InvalidRules();
    error RecipientNotAllowed(address account);
    error SharesLocked(address account, uint256 available);
    error TooManyHolders();

    modifier onlyManager() {
        if (msg.sender != manager) revert NotManager();
        _;
    }

    constructor(address _manager, address _poolMaster, Rules memory _rules)
        ParticipationToken("Dob Participation Token", "PPT")
    {
        if (_rules.lockup > MAX_LOCKUP) revert InvalidRules();
        manager = _manager;
        poolMaster = _poolMaster;
        rules = _rules;
        _setDistributor(_manager, true);
    }

    function isAllowed(address account) public view returns (bool) {
        return approvals[account].until >= block.timestamp;
    }

    /// Shares of `account` that cannot leave it yet.
    function lockedOf(address account) public view returns (uint256 locked) {
        if (isDistributor[account]) return 0;
        Lot[] storage lots = _lots[account];
        // The lockup is the same for every lot, so they are ordered by date.
        for (uint256 i = lots.length; i > 0 && lots[i - 1].unlockAt > block.timestamp; i--) {
            locked += lots[i - 1].amount;
        }
    }

    /// `until` = 0 removes, NO_EXPIRY never expires.
    function setApproval(address[] calldata accounts, uint64 until) external {
        if (!isDistributor[msg.sender]) revert NotDistributor();
        for (uint256 i = 0; i < accounts.length; i++) {
            // A distributor must not undo what the issuer or another one decided.
            if (msg.sender != manager) {
                address by = approvals[accounts[i]].by;
                if (by != address(0) && by != msg.sender) revert NotYourApproval(accounts[i]);
            }
            _setApproval(accounts[i], until, msg.sender);
        }
    }

    function setDistributor(address account, bool enabled) external onlyManager {
        if (account == manager) revert NotManager();
        _setDistributor(account, enabled);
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

    function _setApproval(address account, uint64 until, address by) internal {
        approvals[account] = WalletApproval(until, by);
        emit ApprovalSet(account, until, by);
    }

    /// Distributors are not investors: they have no lockup and do not count.
    function _setDistributor(address account, bool enabled) internal {
        if (isDistributor[account] != enabled) {
            isDistributor[account] = enabled;
            if (balanceOf(account) > 0) {
                if (enabled) holderCount--;
                else holderCount++;
            }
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
            if (from != address(0)) revert RecipientNotAllowed(to);
            _setApproval(to, NO_EXPIRY, manager);
        }

        if (amount > 0 && from != to) {
            bool fromInvestor = from != address(0) && !isDistributor[from];
            if (fromInvestor) {
                uint256 balance = balanceOf(from);
                uint256 available = balance - lockedOf(from);
                // Above the balance, ERC20 gives its own error.
                if (amount > available && amount <= balance) revert SharesLocked(from, available);
                if (amount == balance) holderCount--;
            }
            if (!burning && !isDistributor[to]) {
                if (balanceOf(to) == 0) {
                    holderCount++;
                    if (rules.maxHolders != 0 && holderCount > rules.maxHolders) revert TooManyHolders();
                }
                if (!fromInvestor && rules.lockup != 0) _addLot(to, amount);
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
