// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {IVolatilityOracle} from "./interfaces/IVolatilityOracle.sol";

/// @title VolatilityOracle
/// @notice Keeper-written realized volatility, one observation per Uniswap v4 pool.
/// @dev The owner authorizes keeper addresses. A keeper stores `volatilityBps` (annualized, basis points)
///      and the block timestamp. Reads never revert: an unset pool, a zero timestamp, a future timestamp,
///      or an age past `maxStaleAge` returns `isStale = true`. Age equal to `maxStaleAge` is still fresh.
///      `volatilityBps` uses basis points (10_000 = 100%). It is not a Uniswap fee.
contract VolatilityOracle is IVolatilityOracle {
    /// @notice Largest accepted annualized volatility. 100_000 bps is 1000%.
    uint24 public constant MAX_VOLATILITY_BPS = 100_000;
    /// @notice Shortest allowed staleness window.
    uint32 public constant MIN_STALE_AGE = 30;
    /// @notice Longest allowed staleness window.
    uint32 public constant MAX_STALE_AGE = 14 days;

    struct Observation {
        uint24 volatilityBps;
        uint40 updatedAt;
    }

    /// @notice Age, in seconds, after which a write is stale. The default is one hour.
    uint32 public maxStaleAge = 1 hours;

    address public owner;
    address public pendingOwner;

    mapping(address keeper => bool authorized) public isKeeper;
    mapping(PoolId id => Observation obs) internal _observations;

    event KeeperUpdated(address indexed keeper, bool authorized);
    event VolatilityUpdated(PoolId indexed poolId, uint24 volatilityBps, uint40 updatedAt);
    event MaxStaleAgeUpdated(uint32 maxStaleAge);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPendingOwner();
    error NotKeeper();
    error ZeroAddress();
    error VolatilityOutOfBounds();
    error StaleAgeOutOfBounds();
    error ArrayLengthMismatch();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address owner_) {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        emit MaxStaleAgeUpdated(maxStaleAge);
    }

    // ----------------------------------------------- Admin -----------------------------------------------

    function transferOwnership(address nextOwner) external onlyOwner {
        if (nextOwner == address(0)) revert ZeroAddress();
        pendingOwner = nextOwner;
        emit OwnershipTransferStarted(owner, nextOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Authorize or remove one keeper. The owner is not a keeper unless this is set for the owner.
    function setKeeper(address keeper, bool authorized) external onlyOwner {
        if (keeper == address(0)) revert ZeroAddress();
        isKeeper[keeper] = authorized;
        emit KeeperUpdated(keeper, authorized);
    }

    /// @notice Set how old a write may be and still count as fresh. Age equal to `age` is fresh.
    function setMaxStaleAge(uint32 age) external onlyOwner {
        if (age < MIN_STALE_AGE || age > MAX_STALE_AGE) revert StaleAgeOutOfBounds();
        maxStaleAge = age;
        emit MaxStaleAgeUpdated(age);
    }

    // ----------------------------------------------- Keeper -----------------------------------------------

    /// @notice Store realized volatility for one pool. `updatedAt` is the block timestamp.
    function updateVolatility(PoolId poolId, uint24 volatilityBps) external {
        if (!isKeeper[msg.sender]) revert NotKeeper();
        _write(poolId, volatilityBps);
    }

    /// @notice Store realized volatility for several pools. One out-of-range value reverts the whole call.
    function updateVolatilityBatch(PoolId[] calldata poolIds, uint24[] calldata volatilityBps) external {
        if (!isKeeper[msg.sender]) revert NotKeeper();
        if (poolIds.length != volatilityBps.length) revert ArrayLengthMismatch();
        uint256 length = poolIds.length;
        for (uint256 i; i < length; ++i) {
            _write(poolIds[i], volatilityBps[i]);
        }
    }

    // ----------------------------------------------- Views -----------------------------------------------

    /// @inheritdoc IVolatilityOracle
    function getVolatility(PoolId poolId) external view returns (uint24 volatilityBps, uint40 updatedAt, bool isStale) {
        Observation memory obs = _observations[poolId];
        return (obs.volatilityBps, obs.updatedAt, _isStale(obs.updatedAt));
    }

    // ---------------------------------------------- Internal ---------------------------------------------

    function _write(PoolId poolId, uint24 volatilityBps) internal {
        if (volatilityBps > MAX_VOLATILITY_BPS) revert VolatilityOutOfBounds();
        uint40 stamp = uint40(block.timestamp);
        _observations[poolId] = Observation({volatilityBps: volatilityBps, updatedAt: stamp});
        emit VolatilityUpdated(poolId, volatilityBps, stamp);
    }

    /// @dev `updatedAt == 0` is unset. A timestamp after the block is unusable. Age equal to the window is fresh.
    function _isStale(uint40 updatedAt) internal view returns (bool) {
        if (updatedAt == 0 || updatedAt > block.timestamp) return true;
        return block.timestamp - updatedAt > maxStaleAge;
    }
}
