// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RampV2RegressionTest} from "./regression/RampV2.t.sol";
import {RampV2} from "../../src/v2/core/RampV2.sol";
import {Ramp} from "../../src/core/Ramp.sol";
import {BaseHook} from "../../src/hooks/BaseHook.sol";
import {FeePolicyMath} from "../../src/hooks/FeePolicyMath.sol";
import {MidBlockFeeMath} from "../../src/hooks/MidBlockFeeMath.sol";
import {BaseHookV2} from "../../src/v2/hooks/BaseHookV2.sol";
import {TemporaryFeeAddress} from "../../src/v2/fees/TemporaryFeeAddress.sol";
import {TemporaryFeeController} from "../../src/v2/fees/TemporaryFeeController.sol";
import {TemporaryFeeMath} from "../../src/v2/fees/TemporaryFeeMath.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Vm} from "forge-std/Vm.sol";

import {HookMiner} from "v4-periphery/test/shared/HookMiner.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

contract TemporaryFeeIntegrationTest is RampV2RegressionTest {
    using PoolIdLibrary for PoolKey;

    function test_feeComponentsAreIndependentAndCurrentFeeBypassesTemporary() public {
        PoolId id = _key().toId();
        address policyMath = vm.computeCreateAddress(address(ramp), 2);
        TemporaryFeeController c = TemporaryFeeAddress.ofHook(address(ramp));
        assertEq(address(ramp.midBlockFeeMath()), vm.computeCreateAddress(address(ramp), 1));
        assertEq(address(c), vm.computeCreateAddress(address(ramp), 3));
        assertEq(address(c), address(ramp.temporaryFeeController()));
        assertEq(policyMath.codehash, keccak256(type(FeePolicyMath).runtimeCode));
        assertEq(c.hook(), address(ramp));
        assertEq(address(c.poolManager()), address(manager));

        bytes memory resolve = abi.encodeCall(FeePolicyMath.resolve, (700, 6000, 100, 0, false));
        (bool acceptsPolicy,) = address(c).staticcall(resolve);
        assertFalse(acceptsPolicy, "Temp must not expose the base fee resolver");
        uint24 beforeFailure = ramp.currentFee(id, true);
        // The Temp adapter relies on the original typed resolver call rejecting dirty uint24 bits.
        vm.mockCall(policyMath, abi.encodeWithSelector(FeePolicyMath.resolve.selector), abi.encode(uint256(1 << 24)));
        vm.expectRevert();
        ramp.currentFee(id, true);
        vm.clearMockedCalls();
        vm.etch(address(c), hex"60006000fd");
        vm.expectCall(policyMath, abi.encodeWithSelector(FeePolicyMath.resolve.selector));
        assertEq(ramp.currentFee(id, true), beforeFailure, "base fee must not call Temp");
        vm.expectRevert();
        ramp.executionFee(id, true);
    }

    function test_disabledTemporaryMatchesV1AcrossPolicyAndMidBlock() public {
        (PoolKey memory v2, TemporaryFeeController c) = seedTemporary();
        T.Config memory disabled = policy();
        disabled.tempEnabled = false;
        c.setTemporaryFeeConfig(v2, disabled);

        bytes memory args = abi.encode(manager, address(access), uint24(20000));
        (, bytes32 salt) = HookMiner.find(
            address(this), uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG), type(Ramp).creationCode, args
        );
        Ramp oldHook = new Ramp{salt: salt}(manager, address(access), 20000);
        PoolKey memory v1 = PoolKey(v2.currency0, v2.currency1, v2.fee, v2.tickSpacing, oldHook);
        oldHook.setPoolConfig(v1, 100, 700, 6000);
        manager.initialize(v1, Constants.SQRT_PRICE_1_1);
        wbnb.approve(address(oldHook), type(uint256).max);
        stable.approve(address(oldHook), type(uint256).max);
        oldHook.deposit(v1, -60000, 60000, 1e22, type(uint128).max, type(uint128).max, block.timestamp);
        oldHook.setMidBlockConfig(v1, BaseHook.MidBlockConfig(true, 1, 250000, 3000));
        ramp.setMidBlockConfig(v2, BaseHookV2.MidBlockConfig(true, 1, 250000, 3000));
        for (uint256 i; i < 6; ++i) {
            if (i == 1) {
                oldHook.pokeFee(v1.toId(), 5900, 0, 1 hours);
                ramp.pokeFee(v2.toId(), 5900, 0, 1 hours);
            }
            if (i == 2) {
                oldHook.setPoolAsymmetry(v1, 200, true);
                ramp.setPoolAsymmetry(v2, 200, true);
            }
            if (i == 3) vm.roll(vm.getBlockNumber() + 1);
            if (i == 4) vm.warp(block.timestamp + 2 hours);
            for (uint256 d; d < 2; ++d) {
                assertEq(ramp.currentFee(v2.toId(), d == 0), oldHook.currentFee(v1.toId(), d == 0));
                assertEq(ramp.executionFee(v2.toId(), d == 0), oldHook.executionFee(v1.toId(), d == 0));
            }
            bool direction = i % 2 == 0;
            assertEq(trade(v2, direction, -int256(1e20)), trade(v1, direction, -int256(1e20)));
            (uint160 newPrice,,,) = StateLibrary.getSlot0(manager, v2.toId());
            (uint160 oldPrice,,,) = StateLibrary.getSlot0(manager, v1.toId());
            assertEq(newPrice, oldPrice);
            assertEq(c.temporaryFee(v2.toId(), direction), 0);
        }
    }

    function policy() internal pure returns (T.Config memory) {
        return T.Config(true, 500000, 1000, 2000000, 32787, 3000, 500000, 3000);
    }

    function seedTemporary() internal returns (PoolKey memory key, TemporaryFeeController controller) {
        key = _key();
        manager.initialize(key, Constants.SQRT_PRICE_1_1);
        ramp.deposit(key, -60000, 60000, 1e22, type(uint128).max, type(uint128).max, block.timestamp + 1);
        controller = TemporaryFeeAddress.ofHook(address(ramp));
        assertLe(address(ramp).code.length, 24576);
        assertEq(controller.hook(), address(ramp));
        assertEq(address(controller.poolManager()), address(manager));
        assertEq(controller.authority(), address(access));
        controller.setTemporaryFeeConfig(key, policy());
        wbnb.approve(address(swapRouter), type(uint256).max);
        stable.approve(address(swapRouter), type(uint256).max);
    }

    function trade(PoolKey memory key, bool direction, int256 amount) internal returns (uint24 fee) {
        vm.recordLogs();
        swap(key, direction, amount, "");
        return _recordedSwapFee();
    }

    function _recordedSwapFee() private view returns (uint24 fee) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == topic) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                found = true;
            }
        }
        assertTrue(found);
    }

    function test_temporaryFirstBlockFreeNextBlockChargesAndQuoteDoesNotWrite() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        assertEq(trade(key, false, -int256(1e20)), 700);
        assertEq(c.temporaryFee(id, true), 0);
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 oldState = keccak256(abi.encode(c.stateOf(id)));
        uint24 fee = ramp.executionFee(id, true);
        assertGt(fee, 700);
        assertEq(keccak256(abi.encode(c.stateOf(id))), oldState, "quote wrote state");
        assertEq(trade(key, true, -int256(1e18)), fee);
        assertEq(c.stateOf(id).blockNumber, block.number);
    }

    function test_temporaryCrossBlockLastSwapIsObservedAndReturnCanChargeAgain() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e18));
        T.State memory beforeCross = c.stateOf(id);
        assertGt(beforeCross.blockTempFee, 0);
        trade(key, true, -int256(3e20)); // Last result is pending and below the old EMA.
        assertEq(c.temporaryFee(id, true), 0);
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e18));
        T.State memory afterCross = c.stateOf(id);
        assertEq(afterCross.referenceEma.low, beforeCross.referenceEma.low, "last swap must freeze EMA");
        assertEq(afterCross.referenceEma.high, beforeCross.referenceEma.high);
        assertEq(afterCross.variancePipsSquared, beforeCross.candidateVariance);
    }

    function test_temporaryFailureSkipsBlockAndKeepsCheckpointWithoutReset() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e18));
        T.State memory checkpoint = c.stateOf(id);
        address target = address(c.feeMath());
        bytes memory original = target.code;
        vm.etch(target, hex"60006000fd");
        assertEq(trade(key, true, -int256(1e18)), 700);
        T.State memory failed = c.stateOf(id);
        assertTrue(failed.failed);
        assertEq(failed.referenceEma.low, checkpoint.referenceEma.low);
        assertEq(failed.variancePipsSquared, checkpoint.variancePipsSquared);
        vm.etch(target, original);
        assertEq(c.temporaryFee(id, true), 0, "failure lasts until next block");
        vm.roll(vm.getBlockNumber() + 5);
        assertGt(c.temporaryFee(id, true), 0, "recovery is not a free initialization block");
        uint24 expected = ramp.executionFee(id, true);
        assertEq(trade(key, true, -int256(1e18)), expected);
        assertFalse(c.stateOf(id).failed);
        assertEq(c.stateOf(id).referenceEma.low, checkpoint.referenceEma.low);
    }

    function test_temporaryMalformedAndOutOfGasMathFailOpenButLowCallerGasReverts() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        (bool lowGas,) = address(ramp).staticcall{gas: 150000}(abi.encodeCall(ramp.executionFee, (id, true)));
        assertFalse(lowGas, "underfunded quotes must not receive a discounted fee");
        address target = address(c.feeMath());
        bytes memory original = target.code;
        bytes[5] memory bad = [
            bytes(hex"5b600056"),
            bytes(hex"60006000f3"),
            bytes(hex"600160005260206000f3"),
            bytes(hex"6101a06000f3"),
            bytes(hex"620100006000f3")
        ];
        for (uint256 i; i < bad.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            vm.etch(target, bad[i]);
            assertEq(trade(key, true, -int256(1e18)), 700);
            assertTrue(c.stateOf(id).failed);
            assertTrue(vm.revertToState(snapshot));
        }
        vm.etch(target, original);
        (uint160 current,,,) = StateLibrary.getSlot0(manager, id);
        (T.State memory next, uint24 fee) =
            c.feeMath().transition(policy(), c.stateOf(id), current, true, uint64(block.number));
        bytes memory malformed = abi.encode(next, fee);
        assembly ("memory-safe") { mstore(add(malformed, 320), 2) } // Noncanonical openAbove bool.
        vm.mockCall(target, abi.encodeWithSelector(TemporaryFeeMath.transition.selector), malformed);
        assertEq(trade(key, true, -int256(1e18)), 700);
        assertTrue(c.stateOf(id).failed);
        vm.clearMockedCalls();
    }

    function test_temporarySetterResetAndPauseDoesNotReset() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        bytes32 stateHash = keccak256(abi.encode(c.stateOf(id)));
        ramp.pausePool(key, 10);
        assertEq(keccak256(abi.encode(c.stateOf(id))), stateHash);
        vm.expectRevert();
        swap(key, true, -int256(1e18), "");
        vm.warp(block.timestamp + 11);
        assertEq(keccak256(abi.encode(c.stateOf(id))), stateHash);
        c.setTemporaryFeeConfig(key, policy());
        assertEq(c.stateOf(id).previousSqrtPriceX96, 0);
        vm.roll(vm.getBlockNumber() + 1);
        assertEq(trade(key, true, -int256(1e18)), 700);
        T.Config memory p = policy();
        p.tempEnabled = false;
        c.setTemporaryFeeConfig(key, p);
        assertEq(c.temporaryFee(id, true), 0);
        vm.prank(keeper);
        vm.expectRevert();
        c.setTemporaryFeeConfig(key, policy());
        SwapParams memory params = SwapParams(true, -1, TickMath.MIN_SQRT_PRICE + 1);
        vm.expectRevert(TemporaryFeeController.OnlyHook.selector);
        c.beforeSwap(address(this), key, params, "");
    }

    function test_temporaryAndMidBlockCompose() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1, 250000, 3000));
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e20));
        uint24 baseFee = ramp.currentFee(id, true);
        uint24 tempFee = c.temporaryFee(id, true);
        uint24 totalFee = ramp.executionFee(id, true);
        assertGt(tempFee, 0);
        assertGt(totalFee, baseFee + tempFee);
        assertEq(totalFee, trade(key, true, -int256(1e18)));
    }

    function limitedSwap(PoolKey memory key) external {
        require(msg.sender == address(this));
        swap(key, true, -int256(1e18), "");
    }

    function _coolSwapPath(TemporaryFeeController c) private {
        vm.cool(address(manager));
        vm.cool(address(ramp));
        vm.cool(address(c.feeMath()));
        vm.cool(address(c));
        vm.cool(address(swapRouter));
        vm.cool(address(wbnb));
        vm.cool(address(stable));
        vm.cool(vm.computeCreateAddress(address(ramp), 1));
        vm.cool(vm.computeCreateAddress(address(ramp), 2));
    }

    function _limitedSwapOk(PoolKey memory key, TemporaryFeeController c, uint256 suppliedGas)
        private
        returns (bool ok)
    {
        uint256 snapshot = vm.snapshotState();
        _coolSwapPath(c);
        (ok,) = address(this).call{gas: suppliedGas}(abi.encodeCall(this.limitedSwap, (key)));
        assertTrue(vm.revertToStateAndDelete(snapshot));
    }

    function test_minimumGasLimitIsBoundedAndNeverFree() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        uint24 predicted = ramp.executionFee(key.toId(), true);
        assertGt(predicted, 700);

        uint256 low = 50_000;
        uint256 high = 430_000;
        assertTrue(_limitedSwapOk(key, c, high));
        while (low < high) {
            uint256 mid = (low + high) / 2;
            if (_limitedSwapOk(key, c, mid)) high = mid;
            else low = mid + 1;
        }
        for (uint256 g = 150_000; g < low; g += 5_000) {
            assertFalse(_limitedSwapOk(key, c, g));
        }
        assertFalse(_limitedSwapOk(key, c, low - 1));

        uint64 mathGas = uint64(c.MATH_GAS());
        address math = address(c.feeMath());
        _coolSwapPath(c);
        vm.expectCallMinGas(math, 0, mathGas, abi.encodePacked(TemporaryFeeMath.transition.selector), 2);
        vm.recordLogs();
        (bool ok,) = address(this).call{gas: low}(abi.encodeCall(this.limitedSwap, (key)));
        assertTrue(ok);
        assertEq(_recordedSwapFee(), predicted);
    }

    function test_lowGasSwapRevertsAtomicallyAndExactOutputUsesFullFee() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 stateBefore = keccak256(abi.encode(c.stateOf(id)));
        (uint160 priceBefore,,,) = StateLibrary.getSlot0(manager, id);
        (bool ok,) = address(this).call{gas: 250000}(abi.encodeCall(this.limitedSwap, (key)));
        assertFalse(ok);
        assertEq(keccak256(abi.encode(c.stateOf(id))), stateBefore);
        (uint160 priceAfter,,,) = StateLibrary.getSlot0(manager, id);
        assertEq(priceAfter, priceBefore);
        uint24 predicted = ramp.executionFee(id, true);
        assertGt(predicted, 700);
        assertEq(trade(key, true, int256(1e15)), predicted);
    }

    function test_totalCapAndMidBlockFailureDoNotDisableTemporary() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1, 250000, 3000));
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e20));
        vm.etch(address(ramp.midBlockFeeMath()), hex"60006000fd");
        assertGt(c.temporaryFee(id, true), 0);
        ramp.pokeFee(id, 5900, 0, 1 hours);
        assertEq(ramp.currentFee(id, true), 5900);
        assertEq(ramp.executionFee(id, true), 6000);
        assertEq(trade(key, true, -int256(1e18)), 6000);
        assertFalse(c.stateOf(id).failed);
    }

    function testFuzz_midBlockRawResultPreservesBounds(uint256 raw, bool small) public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        T.Config memory disabled = policy();
        disabled.tempEnabled = false;
        c.setTemporaryFeeConfig(key, disabled);
        PoolId id = key.toId();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1, 250000, 3000));
        trade(key, false, -int256(1e18));
        if (small) raw = bound(raw, 0, 6000);
        vm.mockCall(
            address(ramp.midBlockFeeMath()), abi.encodeWithSelector(MidBlockFeeMath.surcharge.selector), abi.encode(raw)
        );
        uint256 accepted = raw <= 3000 ? raw : 0;
        assertEq(ramp.executionFee(id, true), 700 + accepted);
        ramp.pokeFee(id, 5900, 0, 1 hours);
        uint256 capped = 5900 + accepted;
        assertEq(ramp.executionFee(id, true), capped > 6000 ? 6000 : capped);
    }

    function test_midBlockMalformedResultsKeepTemporaryAndExactCapIsAccepted() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1, 250000, 3000));
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e20));
        uint256 withoutMid = uint256(ramp.currentFee(id, true)) + c.temporaryFee(id, true);
        assertGt(withoutMid, 700);
        bytes memory selector = abi.encodeWithSelector(MidBlockFeeMath.surcharge.selector);
        address mid = address(ramp.midBlockFeeMath());
        uint256[6] memory values = [uint256(0), 1, 3000, 3001, type(uint24).max, type(uint256).max];
        for (uint256 i; i < values.length; ++i) {
            vm.mockCall(mid, selector, abi.encode(values[i]));
            uint256 expected = withoutMid + (values[i] <= 3000 ? values[i] : 0);
            assertEq(ramp.executionFee(id, true), expected > 6000 ? 6000 : expected);
        }
        bytes[4] memory malformed = [new bytes(0), new bytes(31), new bytes(33), new bytes(65536)];
        for (uint256 i; i < malformed.length; ++i) {
            vm.mockCall(mid, selector, malformed[i]);
            assertEq(ramp.executionFee(id, true), withoutMid > 6000 ? 6000 : withoutMid);
        }
        vm.clearMockedCalls();
    }

    function test_configurationBoundsAndEveryWriteClearsObservation() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        for (uint256 i; i < 7; ++i) {
            T.Config memory bad = policy();
            if (i == 0) bad.emaAlphaE6 = 0;
            if (i == 1) bad.emaAlphaE6 = 1000001;
            if (i == 2) bad.tempVolBetaE6 = 0;
            if (i == 3) bad.tempThresholdPips = 0;
            if (i == 4) bad.tempMaxThresholdPips = 999;
            if (i == 5) bad.tempCaptureE6 = 1000001;
            if (i == 6) bad.tempCap = 6001;
            vm.expectRevert(TemporaryFeeController.InvalidConfig.selector);
            c.setTemporaryFeeConfig(key, bad);
        }
        for (uint256 i; i < 8; ++i) {
            trade(key, false, -int256(1e18));
            assertGt(c.stateOf(key.toId()).previousSqrtPriceX96, 0);
            T.Config memory changed = policy();
            if (i == 0) changed.tempEnabled = false;
            if (i == 1) changed.emaAlphaE6++;
            if (i == 2) changed.tempThresholdPips++;
            if (i == 3) changed.tempVolMultE6 = 0;
            if (i == 4) changed.tempVolBetaE6++;
            if (i == 5) changed.tempMaxThresholdPips++;
            if (i == 6) changed.tempCaptureE6++;
            if (i == 7) changed.tempCap--;
            c.setTemporaryFeeConfig(key, changed);
            assertEq(c.stateOf(key.toId()).previousSqrtPriceX96, 0);
            c.setTemporaryFeeConfig(key, policy());
        }
    }

    function test_failedSettlementRollsBackPendingObservation() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 checkpoint = keccak256(abi.encode(c.stateOf(id)));
        if (Currency.unwrap(key.currency0) == address(wbnb)) wbnb.approve(address(swapRouter), 0);
        else stable.approve(address(swapRouter), 0);
        vm.expectRevert();
        swap(key, true, -int256(1e18), "");
        assertEq(keccak256(abi.encode(c.stateOf(id))), checkpoint);
    }

    function test_failureAtNextBlockDoesNotPartiallyCommitPreviousCandidate() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        PoolId id = key.toId();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e18));
        T.State memory checkpoint = c.stateOf(id);
        assertGt(checkpoint.candidateVariance, checkpoint.variancePipsSquared);
        vm.roll(vm.getBlockNumber() + 1);
        address target = address(c.feeMath());
        bytes memory code = target.code;
        vm.etch(target, hex"60006000fd");
        assertEq(trade(key, true, -int256(1e18)), 700);
        vm.etch(target, code);
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, true, -int256(1e18));
        assertEq(c.stateOf(id).referenceEma.low, checkpoint.referenceEma.low);
        assertEq(c.stateOf(id).variancePipsSquared, checkpoint.variancePipsSquared);
        assertFalse(c.stateOf(id).failed);
    }

    function test_temporaryMathFailurePreservesMidBlockCharge() public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        ramp.setMidBlockConfig(key, BaseHookV2.MidBlockConfig(true, 1, 500000, 3000));
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        trade(key, false, -int256(1e20));
        assertEq(ramp.executionFee(key.toId(), true), 6000);
        vm.etch(address(c.feeMath()), hex"60006000fd");
        assertEq(ramp.executionFee(key.toId(), true), 3700);
        assertEq(trade(key, true, -int256(1e18)), 3700);
        assertTrue(c.stateOf(key.toId()).failed);
    }

    function testFuzz_gasSupplyCannotTurnValidMathIntoFeeWaiver(uint32 gasSupply) public {
        (PoolKey memory key, TemporaryFeeController c) = seedTemporary();
        trade(key, false, -int256(1e20));
        vm.roll(vm.getBlockNumber() + 1);
        bytes32 checkpoint = keccak256(abi.encode(c.stateOf(key.toId())));
        SwapParams memory params = SwapParams(true, -int256(1e18), TickMath.MIN_SQRT_PRICE + 1);
        bytes memory input = abi.encodeCall(c.beforeSwap, (address(this), key, params, bytes("")));
        uint256 suppliedGas = bound(gasSupply, 300000, 700000);
        vm.prank(address(ramp));
        (bool ok,) = address(c).call{gas: suppliedGas}(input);
        if (ok) {
            assertFalse(c.stateOf(key.toId()).failed, "healthy math must not fail from caller gas starvation");
            assertGt(c.temporaryFee(key.toId(), true), 0);
        } else {
            assertEq(keccak256(abi.encode(c.stateOf(key.toId()))), checkpoint);
        }
    }
}
