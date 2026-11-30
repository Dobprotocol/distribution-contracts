// SPDX-License-Identifier: BSL-1.0
pragma solidity >=0.8.0 <0.9.0;

import "./ExternalTokenConverter.sol";

/**
 * @title ExternalTokenConverterFactory — deploys and indexes ExternalTokenConverters
 *
 * Permissionless and stateless beyond the index: it holds no funds and has no owner. Anyone can
 * open a route into a pool, but a route only moves B its creator deposits, so a stranger's
 * converter for someone else's pool is an empty shell. The indexer lists routes from
 * {ConverterCreated} and should only surface those whose creator is trusted for that pool
 * (e.g. the pool owner or the B holder that funded it).
 */
contract ExternalTokenConverterFactory {
    address[] public converters;
    mapping(address => bool) public isConverter;
    mapping(address => address[]) internal _byPool;
    mapping(address => address[]) internal _byExternalToken;

    event ConverterCreated(
        address indexed converter,
        address indexed pool,
        address indexed externalToken,
        address bToken,
        address creator,
        address beneficiary,
        uint256 lotSize,
        uint256 bPerLot
    );

    /**
     * @notice Deploy a converter. `p.creator == address(0)` means the caller.
     */
    function createConverter(
        ExternalTokenConverter.Params memory p
    ) external returns (address converter) {
        if (p.creator == address(0)) p.creator = msg.sender;
        // The converter resolves a zero beneficiary to the creator; the index carries the
        // resolved wallet so nobody reading the event mistakes it for "no beneficiary".
        if (p.beneficiary == address(0)) p.beneficiary = p.creator;
        converter = address(new ExternalTokenConverter(p));
        converters.push(converter);
        isConverter[converter] = true;
        _byPool[p.pool].push(converter);
        _byExternalToken[p.externalToken].push(converter);
        emit ConverterCreated(
            converter,
            p.pool,
            p.externalToken,
            p.bToken,
            p.creator,
            p.beneficiary,
            p.lotSize,
            p.bPerLot
        );
    }

    function convertersCount() external view returns (uint256) {
        return converters.length;
    }

    function convertersOfPool(address pool) external view returns (address[] memory) {
        return _byPool[pool];
    }

    function convertersOfExternalToken(address token) external view returns (address[] memory) {
        return _byExternalToken[token];
    }
}
