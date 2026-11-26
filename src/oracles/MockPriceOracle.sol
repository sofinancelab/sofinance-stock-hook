// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPriceOracle} from "../interfaces/IPriceOracle.sol";

/// @title MockPriceOracle
/// @notice Test and Base Sepolia stand-in for a stock price feed. Not a live price source.
/// @dev The deployer is the owner. `set`, `setRevert`, and `setBurnGas` revert for anyone else.
contract MockPriceOracle is IPriceOracle {
    int256 public price;
    uint256 public updatedAt;
    bool public revertOnRead;
    bool public burnGas;
    address public immutable owner;

    error OracleDown();
    error NotOwner();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    function set(int256 price_, uint256 updatedAt_) external onlyOwner {
        price = price_;
        updatedAt = updatedAt_;
    }

    function setRevert(bool revertOnRead_) external onlyOwner {
        revertOnRead = revertOnRead_;
    }

    function setBurnGas(bool burnGas_) external onlyOwner {
        burnGas = burnGas_;
    }

    /// @inheritdoc IPriceOracle
    function latestObservation() external view returns (int256, uint256) {
        if (burnGas) {
            uint256 sink;
            for (uint256 i; i < 10_000; ++i) {
                sink += i + 1;
            }
            if (sink == 0) revert OracleDown();
            revert OracleDown();
        }
        if (revertOnRead) revert OracleDown();
        return (price, updatedAt);
    }
}
