// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";

/**
 * Test doubles for the ExternalTokenConverter suite. Not deployed anywhere.
 */

/// An external token with burn(), like a Virtuals AgentToken.
contract BurnableTestToken is ERC20Burnable {
    constructor(uint256 initialSupply) ERC20("Burnable External", "BEXT") {
        _mint(msg.sender, initialSupply);
    }
}

/// burn() succeeds but moves the tokens elsewhere instead of destroying them.
contract FakeBurnToken is ERC20 {
    constructor(uint256 initialSupply) ERC20("Fake Burn", "FBURN") {
        _mint(msg.sender, initialSupply);
    }

    function burn(uint256 amount) external {
        _transfer(msg.sender, address(0xBEEF), amount);
    }
}

/// Minimal KycRegistry: the owner of the test toggles approvals.
contract MockConverterKyc {
    mapping(address => bool) public isApproved;

    function setApproved(address account, bool approved) external {
        isApproved[account] = approved;
    }
}

/// Answers getParticipationToken and records claimBatch calls, for unit tests that
/// do not need the full pool stack.
contract MockConverterPool {
    address public participationToken;

    constructor(address _participationToken) {
        participationToken = _participationToken;
    }

    function getParticipationToken() external view returns (address) {
        return participationToken;
    }

    function claimBatch(address, address, uint256[] calldata) external pure returns (uint256) {
        revert("NothingClaimed");
    }
}
