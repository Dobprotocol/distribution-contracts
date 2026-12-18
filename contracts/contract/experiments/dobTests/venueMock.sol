// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// Test double for a market venue (an AMM adapter, an order book): it holds
/// shares for others and moves them only when a trade says so. It has no way
/// to forward anything else it receives. Not deployed anywhere.
contract MockVenue {
    function send(IERC20 token, address to, uint256 amount) external {
        token.transfer(to, amount);
    }
}
