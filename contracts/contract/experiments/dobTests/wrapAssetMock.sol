// SPDX-License-Identifier: BSL-1.0
pragma solidity ^0.8.2;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Tests only: an issuer's existing token, optionally permissioned or with a fee.
contract WrapAsset is ERC20 {
    uint256 public feeBps;
    bool public restricted;
    mapping(address => bool) public allowed;

    constructor(uint256 supply) ERC20("Existing Asset", "ASSET") {
        _mint(msg.sender, supply);
    }

    function setFee(uint256 bps) external {
        feeBps = bps;
    }

    function setRestricted(bool on) external {
        restricted = on;
    }

    function setAllowed(address account, bool on) external {
        allowed[account] = on;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        require(!restricted || allowed[to], "not allowed");
        uint256 fee = (amount * feeBps) / 10000;
        if (fee > 0) _burn(from, fee);
        super._transfer(from, to, amount - fee);
    }
}
