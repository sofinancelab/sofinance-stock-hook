// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPriceOracle} from "../interfaces/IPriceOracle.sol";
import {IPyth} from "../interfaces/IPyth.sol";

/// @title PythOracleAdapter
/// @notice Adapts one Pyth price id to `IPriceOracle`.
/// @dev Uses `getPriceUnsafe` so an old publish time is returned instead of reverting. The hook decides age.
///      The returned price is `price * 10^expo`, rounded toward zero. A negative exponent is the normal Pyth
///      scale and is applied by division. A confidence interval wider than `maxConfBps` becomes `(0, 0)`,
///      which the hook charges as stale.
contract PythOracleAdapter is IPriceOracle {
    IPyth public immutable pyth;
    bytes32 public immutable priceId;
    /// @notice Maximum `conf / price` in basis points. A wider interval is unusable. Equality is still accepted.
    uint32 public immutable maxConfBps;

    error InvalidPythConfig();

    int32 internal constant MIN_EXPO = -18;
    int32 internal constant MAX_EXPO = 18;
    uint32 internal constant MAX_CONF_BPS = 10_000;

    constructor(address pyth_, bytes32 priceId_, uint32 maxConfBps_) {
        if (pyth_ == address(0) || priceId_ == bytes32(0) || maxConfBps_ == 0 || maxConfBps_ > MAX_CONF_BPS) {
            revert InvalidPythConfig();
        }
        pyth = IPyth(pyth_);
        priceId = priceId_;
        maxConfBps = maxConfBps_;
    }

    /// @inheritdoc IPriceOracle
    /// @dev Decodes the price with a length check. A short success payload is not catchable with `try/catch`.
    function latestObservation() external view returns (int256 price, uint256 updatedAt) {
        (bool success, bytes memory data) = address(pyth).staticcall(abi.encodeCall(IPyth.getPriceUnsafe, (priceId)));
        if (!success || data.length < 128) return (0, 0);

        int64 raw;
        uint64 conf;
        int32 expo;
        uint256 published;
        assembly ("memory-safe") {
            // Sign-extend the signed words and mask `conf`. Dirty high bits must not change the scale.
            // `published` is a full ABI word.
            raw := signextend(7, mload(add(data, 32)))
            conf := and(mload(add(data, 64)), 0xffffffffffffffff)
            expo := signextend(3, mload(add(data, 96)))
            published := mload(add(data, 128))
        }
        if (raw <= 0 || published == 0 || expo < MIN_EXPO || expo > MAX_EXPO) return (0, 0);

        uint256 mantissa = uint256(uint64(raw));
        // `conf` and `price` share `expo`, so the ratio does not depend on the exponent.
        if (uint256(conf) * 10_000 > mantissa * uint256(maxConfBps)) return (0, 0);

        (int256 scaled, bool ok) = _applyExpo(mantissa, expo);
        if (!ok || scaled <= 0) return (0, 0);
        return (scaled, published);
    }

    /// @dev A negative exponent divides. A positive exponent multiplies. Overflow or a zero result is unusable.
    function _applyExpo(uint256 mantissa, int32 expo) internal pure returns (int256 scaled, bool ok) {
        if (expo == 0) return (int256(mantissa), true);
        if (expo > 0) {
            uint256 factor = _pow10(uint32(expo));
            if (mantissa > type(uint256).max / factor) return (0, false);
            uint256 product = mantissa * factor;
            if (product > uint256(type(int256).max)) return (0, false);
            return (int256(product), true);
        }
        uint256 quotient = mantissa / _pow10(uint32(-expo));
        if (quotient == 0 || quotient > uint256(type(int256).max)) return (0, false);
        return (int256(quotient), true);
    }

    function _pow10(uint32 exp) internal pure returns (uint256 result) {
        result = 1;
        for (uint32 i = 0; i < exp; ++i) {
            result *= 10;
        }
    }
}
