// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "./PermissionedParticipationToken.sol";

/**
 * @title PermissionedTokenFactory
 * @notice Creates the participation token of a pool with permissioned trades.
 *
 * Creating such a pool takes two transactions from the same wallet: this one,
 * then PoolMaster.create*Pool(..., participationToken = token). It lives apart
 * because PoolMaster is about 1 KB under the EIP-170 size limit and already
 * accepts existing tokens. ComplianceWrapperFactory does the same for a token
 * that already exists; they are two contracts because of that same limit.
 */
contract PermissionedTokenFactory {
    address public immutable poolMaster;

    /// Tokens created here, so anyone can tell a real one from a look-alike.
    mapping(address => bool) public isPermissionedToken;

    event PermissionedTokenCreated(address indexed token, address indexed manager, uint256 totalShares);

    constructor(address _poolMaster) {
        require(_poolMaster != address(0), "zero pool master");
        poolMaster = _poolMaster;
    }

    /// `msg.sender` becomes the manager. Holders in `users` start approved.
    function createToken(
        address[] calldata users,
        uint256[] calldata shares,
        PermissionedParticipationToken.Rules calldata rules
    ) external returns (address) {
        uint256 total = 0;
        for (uint256 i = 0; i < shares.length; i++) {
            total += shares[i];
        }
        require(total > 0, "no shares");

        PermissionedParticipationToken token = new PermissionedParticipationToken(msg.sender, poolMaster, rules);
        token.mint_participants(total, users, shares, false);

        isPermissionedToken[address(token)] = true;
        emit PermissionedTokenCreated(address(token), msg.sender, total);
        return address(token);
    }
}
