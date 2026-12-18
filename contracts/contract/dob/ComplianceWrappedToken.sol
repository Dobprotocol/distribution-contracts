// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "./PermissionedParticipationToken.sol";
import "../../interface/dob/PoolMasterInterface.sol";
import "../../interface/dob/PoolMasterConfigInterface.sol";

/**
 * @title ComplianceWrappedToken
 * @notice Wraps a token that already exists so it can be sold under the rules of
 * a market. One wrapped share is backed by `lotSize` units of the underlying,
 * held here.
 *
 * It IS the participation token of its pool, so payouts and the marketplace work
 * on the wrapped shares with no extra code.
 *
 * Leaving the wrapper leaves its rules, so only the manager can unwrap until it
 * opens redemptions. Locked shares never can.
 */
contract ComplianceWrappedToken is PermissionedParticipationToken {
    using SafeERC20 for IERC20;

    IERC20 public immutable underlying;
    uint256 public immutable lotSize;
    bool public redemptionsOpen;

    event Wrapped(address indexed to, uint256 shares);
    event Unwrapped(address indexed from, uint256 shares);
    event RedemptionsSet(bool open);

    error RedemptionsClosed();
    error NotBacked();
    error NothingToSweep();

    constructor(address _manager, address _poolMaster, Rules memory _rules, IERC20 _underlying, uint256 _lotSize)
        PermissionedParticipationToken(_manager, _poolMaster, _rules)
    {
        if (_lotSize == 0) revert InvalidRules();
        underlying = _underlying;
        lotSize = _lotSize;
    }

    /// The underlying may pay its holders in ETH; see `sweep`.
    receive() external payable {}

    /// Only the issuer adds shares: more supply means a smaller part for each one.
    /// Never above the shares limit PoolMaster checked when the pool was created.
    function wrap(address to, uint256 shares) external onlyManager {
        underlying.safeTransferFrom(msg.sender, address(this), shares * lotSize);
        _mint(to, shares);
        address config = PoolMasterInterface(poolMaster).getPoolMasterConfig();
        if (totalSupply() > PoolMasterConfigInterface(config).getSharesLimit()) revert InvalidRules();
        emit Wrapped(to, shares);
    }

    function unwrap(uint256 shares) external {
        if (!redemptionsOpen && msg.sender != manager) revert RedemptionsClosed();
        _burn(msg.sender, shares);
        underlying.safeTransfer(msg.sender, shares * lotSize);
        emit Unwrapped(msg.sender, shares);
    }

    function setRedemptionsOpen(bool open) external onlyManager {
        redemptionsOpen = open;
        emit RedemptionsSet(open);
    }

    /// Whatever arrives here beyond the backing (income of the underlying, a
    /// rebase) goes to the manager, who can deposit it in the pool.
    function sweep(address token) external onlyManager {
        if (token == address(0)) {
            uint256 value = address(this).balance;
            if (value == 0) revert NothingToSweep();
            Address.sendValue(payable(manager), value);
            return;
        }
        uint256 held = IERC20(token).balanceOf(address(this));
        uint256 backing = token == address(underlying) ? totalSupply() * lotSize : 0;
        if (held <= backing) revert NothingToSweep();
        IERC20(token).safeTransfer(manager, held - backing);
    }

    /// No share exists without its underlying already here. Checked on every mint,
    /// so a token that charges a fee on transfer is refused.
    function _beforeTokenTransfer(
        address from,
        address to,
        uint256 amount
    ) internal override {
        if (from == address(0) && underlying.balanceOf(address(this)) < (totalSupply() + amount) * lotSize) {
            revert NotBacked();
        }
        super._beforeTokenTransfer(from, to, amount);
    }
}
