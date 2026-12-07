// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TemporaryFeeMath} from "../../../src/v2/fees/TemporaryFeeMath.sol";
import {TemporaryFeeTypes as T} from "../../../src/v2/fees/TemporaryFeeTypes.sol";

/// @dev Test-only accessors; production exposes only the complete transition.
contract TemporaryFeeMathHarness is TemporaryFeeMath {
    function square(uint160 q) external pure returns (T.Price memory) {
        return _square(q);
    }

    function impactPips(T.Price memory p, uint160 q) external pure returns (uint64) {
        return _impactPips(p, q);
    }

    function priceEma(T.Price memory p, uint160 q, uint32 w) external pure returns (T.Price memory) {
        return _priceEma(p, q, w);
    }

    function varianceEma(uint64 v, uint64 d, uint32 w) external pure returns (uint64) {
        return _varianceEma(v, d, w);
    }

    function openBlock(T.Price memory p, uint64 v, uint160 q, T.Config memory c)
        external
        pure
        returns (T.Price memory, uint64, uint24, bool)
    {
        return _openBlock(p, v, q, c);
    }

    function surcharge(T.Price memory p, uint160 q, bool direction, bool up, uint24 cap, uint32 capture)
        external
        pure
        returns (uint24)
    {
        return _surcharge(p, q, direction, up, cap, capture);
    }

    function touched(T.Price memory p, uint160 beforePrice, uint160 afterPrice) external pure returns (bool) {
        return _touched(p, beforePrice, afterPrice);
    }
}
