// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Units and wire types for the Temporary fee policy.
library TemporaryFeeTypes {
    struct Config {
        bool tempEnabled;
        uint32 emaAlphaE6;
        uint32 tempThresholdPips;
        uint32 tempVolMultE6;
        uint32 tempVolBetaE6;
        uint32 tempMaxThresholdPips;
        uint32 tempCaptureE6;
        uint24 tempCap;
    }

    /// @dev Exact unsigned Q128.192 price, high * 2^256 + low.
    /// Squaring a uint160 sqrtPriceX96 needs 320 bits, not 256.
    struct Price {
        uint256 low;
        uint64 high;
    }

    /// @dev referenceEma/variance are the last confirmed checkpoint. A block's
    /// candidates are committed only after its last swap is observed next block.
    struct State {
        Price referenceEma;
        uint64 variancePipsSquared;
        Price candidateEma;
        uint64 candidateVariance;
        uint64 blockNumber;
        uint160 previousSqrtPriceX96;
        uint24 blockTempFee;
        bool openAbove;
        bool crossed;
        bool failed;
    }
}
