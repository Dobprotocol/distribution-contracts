// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "./ComplianceWrappedToken.sol";

/**
 * @title ComplianceWrapperFactory
 * @notice Wraps an existing token into the participation token of a new pool.
 *
 * The caller first approves this contract for `total shares * lotSize` of the
 * underlying. If the underlying only moves to approved wallets, call it with no
 * shares, approve the new wrapper in the underlying, and then use `wrap`.
 */
contract ComplianceWrapperFactory {
    using SafeERC20 for IERC20;

    address public immutable poolMaster;
    mapping(address => bool) public isWrapper;

    event WrapperCreated(
        address indexed token,
        address indexed manager,
        address indexed underlying,
        uint256 lotSize,
        uint256 totalShares
    );

    constructor(address _poolMaster) {
        require(_poolMaster != address(0), "zero pool master");
        poolMaster = _poolMaster;
    }

    function createWrapper(
        IERC20 underlying,
        uint256 lotSize,
        address[] calldata users,
        uint256[] calldata shares,
        PermissionedParticipationToken.Rules calldata rules
    ) external returns (address) {
        uint256 total = 0;
        for (uint256 i = 0; i < shares.length; i++) {
            total += shares[i];
        }

        ComplianceWrappedToken token =
            new ComplianceWrappedToken(msg.sender, poolMaster, rules, underlying, lotSize);
        isWrapper[address(token)] = true;

        if (total > 0) {
            underlying.safeTransferFrom(msg.sender, address(token), total * lotSize);
            token.mint_participants(total, users, shares, false);
        }
        emit WrapperCreated(address(token), msg.sender, address(underlying), lotSize, total);
        return address(token);
    }
}
