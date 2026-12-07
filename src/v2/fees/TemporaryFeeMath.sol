// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TemporaryFeeTypes as T} from "./TemporaryFeeTypes.sol";

/// @notice Stateless integer arithmetic for a PRICE EMA (not a sqrt-price EMA).
/// @dev No assets, roles, storage or callbacks. Callers apply a bounded call and
/// preserve their last checkpoint on failure. All movement rounds toward the old value.
contract TemporaryFeeMath {
    uint256 private constant E6 = 1_000_000;
    // Exact policy-equivalent saturation for Controller-validated configurations:
    // thresholds <= uint32.max; tempCap <= 1e6; nonzero capture >= 1.
    // At this impact every threshold is met and even capture=1 reaches every cap.
    // Re-derive this bound if the permitted fee cap or capture units change.
    uint64 private constant MAX_RELEVANT_IMPACT_PIPS = 1_000_000_000_000;

    error InvalidPrice();
    error InvalidWeight();
    error ImpactOutOfRange(); // Retained for ABI compatibility; legal price ratios no longer use it.

    function _square(uint160 sqrtPriceX96) internal pure returns (T.Price memory p) {
        if (sqrtPriceX96 == 0) revert InvalidPrice();
        uint256 q = sqrtPriceX96;
        uint256 lo;
        uint256 hi;
        assembly ("memory-safe") {
            lo := mul(q, q)
            let mm := mulmod(q, q, not(0))
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
        p = T.Price(lo, uint64(hi)); // uint160^2 is strictly below 2^320.
    }

    /// @notice min(floor(abs(current / referencePrice - 1) * 1e6), 1e12), using full prices.
    function _impactPips(T.Price memory referencePrice, uint160 currentSqrtPriceX96) internal pure returns (uint64) {
        if (referencePrice.high == 0 && referencePrice.low == 0) revert InvalidPrice();
        T.Price memory current = _square(currentSqrtPriceX96);
        T.Price memory difference =
            _compare(current, referencePrice) >= 0 ? _sub(current, referencePrice) : _sub(referencePrice, current);
        (uint256 dh, uint256 dl) = _multiply(difference, E6);
        (uint256 rh, uint256 rl) = _multiply(referencePrice, MAX_RELEVANT_IMPACT_PIPS);
        if (_gte(dh, dl, rh, rl)) return MAX_RELEVANT_IMPACT_PIPS;
        uint256 low;
        uint256 high = MAX_RELEVANT_IMPACT_PIPS - 1;
        // Fixed upper bound: at most 40 binary-search comparisons, even at extreme prices.
        while (low < high) {
            uint256 mid = (low + high + 1) / 2;
            (rh, rl) = _multiply(referencePrice, mid);
            if (_gte(dh, dl, rh, rl)) low = mid;
            else high = mid - 1;
        }
        return uint64(low);
    }

    function _priceEma(T.Price memory previous, uint160 openSqrtPriceX96, uint32 emaAlphaE6)
        internal
        pure
        returns (T.Price memory)
    {
        if (emaAlphaE6 == 0 || emaAlphaE6 > E6) revert InvalidWeight();
        if (previous.high == 0 && previous.low == 0) revert InvalidPrice();
        T.Price memory open = _square(openSqrtPriceX96);
        bool up = _compare(open, previous) >= 0;
        T.Price memory delta = up ? _sub(open, previous) : _sub(previous, open);
        (uint256 hi, uint256 lo) = _multiply(delta, emaAlphaE6);
        T.Price memory movement = _divideE6(hi, lo);
        return up ? _add(previous, movement) : _sub(previous, movement);
    }

    function _varianceEma(uint64 previous, uint64 impact, uint32 tempVolBetaE6) internal pure returns (uint64) {
        if (tempVolBetaE6 == 0 || tempVolBetaE6 > E6) revert InvalidWeight();
        // The 100% sample cap is independent of policy-equivalent impact saturation.
        uint256 d = impact > E6 ? E6 : impact;
        uint256 sample = d * d;
        uint256 next = sample >= previous
            ? uint256(previous) + (sample - previous) * tempVolBetaE6 / E6
            : uint256(previous) - (previous - sample) * tempVolBetaE6 / E6;
        return uint64(next); // Convex update of two uint64 values, rounding toward previous.
    }

    function _openBlock(
        T.Price memory referencePrice,
        uint64 previousVariance,
        uint160 openSqrtPriceX96,
        T.Config memory c
    ) internal pure returns (T.Price memory candidateEma, uint64 candidateVariance, uint24 blockFee, bool openAbove) {
        uint64 impact = _impactPips(referencePrice, openSqrtPriceX96);
        uint256 thresholdSquared = uint256(previousVariance) * c.tempVolMultE6 * c.tempVolMultE6 / 1e12;
        uint256 lower = uint256(c.tempThresholdPips) * c.tempThresholdPips;
        uint256 upper = uint256(c.tempMaxThresholdPips) * c.tempMaxThresholdPips;
        if (thresholdSquared < lower) thresholdSquared = lower;
        if (thresholdSquared > upper) thresholdSquared = upper;
        if (uint256(impact) * impact >= thresholdSquared) {
            uint256 fee = uint256(impact) * c.tempCaptureE6 / E6;
            blockFee = uint24(fee > c.tempCap ? c.tempCap : fee);
        }
        openAbove = _compare(_square(openSqrtPriceX96), referencePrice) > 0;
        candidateEma = _priceEma(referencePrice, openSqrtPriceX96, c.emaAlphaE6);
        candidateVariance = _varianceEma(previousVariance, impact, c.tempVolBetaE6);
    }

    function _surcharge(
        T.Price memory referencePrice,
        uint160 currentSqrtPriceX96,
        bool zeroForOne,
        bool openAbove,
        uint24 blockFee,
        uint32 tempCaptureE6
    ) internal pure returns (uint24) {
        if (blockFee == 0 || tempCaptureE6 == 0 || zeroForOne != openAbove) return 0;
        int256 side = _compare(_square(currentSqrtPriceX96), referencePrice);
        if (side == 0 || (side > 0) != openAbove) return 0;
        uint256 fee = uint256(_impactPips(referencePrice, currentSqrtPriceX96)) * tempCaptureE6 / E6;
        return uint24(fee > blockFee ? blockFee : fee);
    }

    function _touched(T.Price memory referencePrice, uint160 previousSqrtPriceX96, uint160 currentSqrtPriceX96)
        internal
        pure
        returns (bool)
    {
        int256 previous = _compare(_square(previousSqrtPriceX96), referencePrice);
        int256 current = _compare(_square(currentSqrtPriceX96), referencePrice);
        return previous == 0 || current == 0 || (previous > 0) != (current > 0);
    }

    /// @notice One beforeSwap transition, shared verbatim by execution and view simulation.
    function transition(T.Config memory c, T.State memory s, uint160 price, bool zeroForOne, uint64 blockNumber)
        external
        pure
        returns (T.State memory next, uint24 fee)
    {
        if (s.failed && s.blockNumber == blockNumber) return (s, 0);
        if (s.referenceEma.low == 0 && s.referenceEma.high == 0) {
            s.referenceEma = _square(price);
            s.candidateEma = s.referenceEma;
            s.blockNumber = blockNumber;
            s.previousSqrtPriceX96 = price;
            s.failed = false;
            return (s, 0); // Entire initialization block is free.
        }
        if (!s.failed && s.previousSqrtPriceX96 != 0) {
            s.crossed = s.crossed || _touched(s.referenceEma, s.previousSqrtPriceX96, price);
        }
        if (s.blockNumber != blockNumber) {
            if (!s.failed) {
                // This includes the LAST swap of the previous active block.
                if (!s.crossed) s.referenceEma = s.candidateEma;
                s.variancePipsSquared = s.candidateVariance;
            }
            // On recovery discard the unobserved interval and keep the old checkpoint.
            (s.candidateEma, s.candidateVariance, s.blockTempFee, s.openAbove) =
                _openBlock(s.referenceEma, s.variancePipsSquared, price, c);
            s.blockNumber = blockNumber;
            s.crossed = false;
            s.failed = false;
        }
        s.previousSqrtPriceX96 = price;
        fee = _surcharge(s.referenceEma, price, zeroForOne, s.openAbove, s.blockTempFee, c.tempCaptureE6);
        return (s, fee);
    }

    function _compare(T.Price memory a, T.Price memory b) private pure returns (int256) {
        if (a.high != b.high) return a.high > b.high ? int256(1) : int256(-1);
        if (a.low != b.low) return a.low > b.low ? int256(1) : int256(-1);
        return 0;
    }

    function _sub(T.Price memory a, T.Price memory b) private pure returns (T.Price memory p) {
        // Every caller orders a >= b. Explicit borrow preserves all 320 bits.
        unchecked {
            p = T.Price(a.low - b.low, a.high - b.high - (a.low < b.low ? 1 : 0));
        }
    }

    function _add(T.Price memory a, T.Price memory b) private pure returns (T.Price memory p) {
        // Only used for a convex EMA update, whose result fits in 320 bits.
        unchecked {
            p.low = a.low + b.low;
            p.high = a.high + b.high + (p.low < a.low ? 1 : 0);
        }
    }

    function _multiply(T.Price memory a, uint256 small) private pure returns (uint256 hi, uint256 lo) {
        uint256 low = a.low;
        uint256 carry;
        assembly ("memory-safe") {
            lo := mul(low, small)
            let mm := mulmod(low, small, not(0))
            carry := sub(sub(mm, lo), lt(mm, lo))
        }
        hi = uint256(a.high) * small + carry; // small <= 1e12; the high word needs at most 104 bits.
    }

    function _divideE6(uint256 hi, uint256 lo) private pure returns (T.Price memory p) {
        // Long division in base 2^128. Each partial dividend fits uint256.
        uint256 quotientHigh = hi / E6;
        uint256 dividend = ((hi % E6) << 128) | (lo >> 128);
        uint256 upper = dividend / E6;
        dividend = ((dividend % E6) << 128) | uint128(lo);
        p = T.Price((upper << 128) | (dividend / E6), uint64(quotientHigh));
    }

    function _gte(uint256 ah, uint256 al, uint256 bh, uint256 bl) private pure returns (bool) {
        return ah > bh || (ah == bh && al >= bl);
    }
}
