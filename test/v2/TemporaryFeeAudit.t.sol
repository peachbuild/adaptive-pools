// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TemporaryFeeIntegrationTest} from "./TemporaryFeeIntegration.t.sol";
import {BaseHookV2} from "../../src/v2/hooks/BaseHookV2.sol";
import {TemporaryFeeController} from "../../src/v2/fees/TemporaryFeeController.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

/// @notice Regression for a valid price excursion beyond the former uint32 impact limit.
contract TemporaryFeeAuditTest is TemporaryFeeIntegrationTest {
    using PoolIdLibrary for PoolKey;

    function test_audit_validPoolPriceExcursionChargesAndAdvancesNormally() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        // Establish the reference at price 1 and move through the end of the
        // supplied liquidity to a valid sqrt price of 70 (price 4,900).
        uint160 highPrice = uint160(uint256(70) << 96);
        swapRouter.swap(key, SwapParams(false, -int256(1e25), highPrice), PoolSwapTest.TestSettings(false, false), "");
        (uint160 actual,,,) = StateLibrary.getSlot0(manager, id);
        assertEq(actual, highPrice);
        T.State memory checkpoint = c.stateOf(id);
        assertEq(checkpoint.referenceEma.low, uint256(1) << 192);
        vm.roll(vm.getBlockNumber() + 1);
        // impact = 4,899,000,000 pips > uint32.max. The documented formula
        // exceeds the trigger and should charge tempCap on the return direction.
        assertEq(c.temporaryFee(id, true), 3000);
        assertEq(trade(key, true, -int256(1e18)), 3700);
        T.State memory next = c.stateOf(id);
        assertFalse(next.failed);
        assertEq(next.candidateEma.low, uint256(4901) << 191);
        assertEq(next.candidateEma.high, 0);
        assertEq(next.candidateVariance, 32787000000);
        // Returning inside the old representable range still charges in this block.
        (actual,,,) = StateLibrary.getSlot0(manager, id);
        assertLt(actual, uint160(uint256(21) << 96));
        assertGt(actual, uint160(uint256(2) << 96));
        assertEq(c.temporaryFee(id, true), 3000);
        assertEq(trade(key, true, -int256(1e18)), 3700);
        vm.roll(vm.getBlockNumber() + 1);
        // Price remains above the old EMA=1 but below the new candidate=2450.5:
        // commit the candidate, then charge the opposite (upward) return direction.
        assertEq(c.temporaryFee(id, true), 0);
        assertEq(c.temporaryFee(id, false), 3000);
        assertEq(trade(key, false, -int256(1e18)), 3700);
        assertEq(c.stateOf(id).referenceEma.low, next.candidateEma.low);
        assertEq(c.stateOf(id).variancePipsSquared, next.candidateVariance);
        assertFalse(c.stateOf(id).failed);
    }

    function test_audit_shortPreviewReturndataReverts() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        bytes memory code = address(c).code;

        // 0-byte return (STOP)
        vm.etch(address(c), hex"00");
        vm.expectRevert();
        ramp.executionFee(id, true);

        // 31-byte return
        vm.etch(address(c), hex"601f6000f3");
        vm.expectRevert();
        ramp.executionFee(id, true);

        // 33-byte return
        vm.etch(address(c), hex"60216000f3");
        vm.expectRevert();
        ramp.executionFee(id, true);

        vm.etch(address(c), code);
        assertEq(ramp.executionFee(id, true), 700);
    }

    function test_audit_benignOpeningOrthogonalMidBlockAndNextBlockTemporary() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1000, 500000, 3000));

        // Block 1: seed referenceEma near 1.0 (initialization block is free).
        assertEq(trade(key, false, -int256(1e15)), 700);
        vm.roll(vm.getBlockNumber() + 1);

        // Block 2, Swap 1: benign opening near referenceEma leaves blockTempFee == 0.
        assertEq(trade(key, false, -int256(1e15)), 700);
        assertEq(c.stateOf(id).blockTempFee, 0);

        // Block 2, Swap 2: large outward move away from referenceEma pays zero surcharge by design.
        assertEq(trade(key, false, -int256(2e20)), 700);

        // Block 2, Swap 3: intra-block reversion is charged once by MidBlock without TempFee double-counting.
        assertEq(c.temporaryFee(id, true), 0);
        assertEq(ramp.executionFee(id, true), 3700);
        assertEq(trade(key, true, -int256(5e19)), 3700);

        // Block 3: MidBlock resets and TempFee seamlessly covers the remaining cross-block deviation.
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(c.temporaryFee(id, true), 3000);
        assertEq(ramp.executionFee(id, true), 3700);
        assertEq(trade(key, true, -int256(1e18)), 3700);
        assertEq(c.stateOf(id).blockTempFee, 3000);
    }
}
