// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RwaRampV2RegressionTest} from "./regression/RwaRampV2.t.sol";
import {RampETHV2RegressionTest} from "./regression/RampETHV2.t.sol";
import {TemporaryFeeAddress} from "../../src/v2/fees/TemporaryFeeAddress.sol";
import {TemporaryFeeController} from "../../src/v2/fees/TemporaryFeeController.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {SessionLib} from "../../src/rwa/SessionLib.sol";
import {Vm} from "forge-std/Vm.sol";

library TemporaryProductAssertions {
    function chargedFee(Vm.Log[] memory logs, address manager) internal pure returns (uint24 fee) {
        bytes32 topic = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == manager && logs[i].topics[0] == topic) {
                (,,,,, fee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                return fee;
            }
        }
        revert("Swap event missing");
    }
}

contract TemporaryFeeRwaTest is RwaRampV2RegressionTest {
    using PoolIdLibrary for PoolKey;

    function test_rwaFeeFloorForwardingPreservesAbiValidation() public {
        PoolId id = _key().toId();
        SessionLib.FloorConfig memory cfg = ramp.floorConfig(id);
        bytes memory input = abi.encodeWithSelector(ramp.feeFloorAt.selector, id, cfg, TUESDAY_OPEN);
        (bool hookOk, bytes memory hookOut) = address(ramp).staticcall(input);
        (bool calendarOk, bytes memory calendarOut) = address(ramp.marketCalendar()).staticcall(input);
        assertTrue(hookOk && calendarOk);
        assertEq(hookOut, calendarOut);
        uint256[9] memory widths = [uint256(24), 24, 24, 8, 24, 32, 24, 32, 32];
        for (uint256 i; i < widths.length; ++i) {
            bytes memory bad = abi.encodeWithSelector(ramp.feeFloorAt.selector, id, cfg, TUESDAY_OPEN);
            uint256 invalidWord = uint256(1) << widths[i];
            assembly ("memory-safe") { mstore(add(add(bad, 68), mul(i, 32)), invalidWord) }
            (hookOk, hookOut) = address(ramp).staticcall(bad);
            (calendarOk, calendarOut) = address(ramp.marketCalendar()).staticcall(bad);
            assertFalse(hookOk);
            assertFalse(calendarOk);
            assertEq(hookOut, calendarOut);
        }
        assembly ("memory-safe") { mstore(input, sub(mload(input), 1)) }
        (hookOk,) = address(ramp).staticcall(input);
        assertFalse(hookOk);
    }

    function test_rwaEnabledTemporaryComposesWithCalendarAndPoke() public {
        vm.warp(TUESDAY_OPEN + 10 minutes);
        assertLe(address(ramp).code.length, 24576);
        PoolKey memory key = _key();
        PoolId id = key.toId();
        manager.initialize(key, Constants.SQRT_PRICE_1_1);
        ramp.deposit(key, -60000, 60000, 1e22, type(uint128).max, type(uint128).max, block.timestamp);
        TemporaryFeeController c = TemporaryFeeAddress.ofHook(address(ramp));
        c.setTemporaryFeeConfig(key, T.Config(true, 500000, 1000, 2000000, 32787, 3000, 500000, 1500));
        stock.approve(address(swapRouter), type(uint256).max);
        stable.approve(address(swapRouter), type(uint256).max);
        swap(key, false, -int256(1e20), "");
        vm.roll(vm.getBlockNumber() + 1);
        ramp.pokeFee(id, 100, 0, 1 hours);
        uint24 predicted = ramp.executionFee(id, true);
        assertGt(predicted, ramp.currentFee(id, true));
        vm.recordLogs();
        swap(key, true, -int256(1e18), "");
        assertEq(TemporaryProductAssertions.chargedFee(vm.getRecordedLogs(), address(manager)), predicted);
        bytes32 stateBefore = keccak256(abi.encode(c.stateOf(id)));
        ramp.setDayOverrides(id, 202601, uint64(1) << 12);
        assertEq(keccak256(abi.encode(c.stateOf(id))), stateBefore, "calendar changes must not reset EMA");
    }
}

contract TemporaryFeeNativeTest is RampETHV2RegressionTest {
    using PoolIdLibrary for PoolKey;

    function test_nativeTemporaryQuoteMatchesSwapAndPreservesSettlement() public {
        assertLe(address(ramp).code.length, 24576);
        PoolKey memory key = _key();
        PoolId id = key.toId();
        manager.initialize(key, Constants.SQRT_PRICE_1_1);
        ramp.deposit{value: 10 ether}(key, -60000, 60000, 1e19, 10 ether, type(uint128).max, block.timestamp);
        TemporaryFeeAddress.ofHook(address(ramp))
            .setTemporaryFeeConfig(key, T.Config(true, 500000, 1000, 2000000, 32787, 3000, 500000, 3000));
        stable.approve(address(swapRouter), type(uint256).max);
        swapNativeInput(key, false, -int256(1e17), "", 0);
        vm.roll(vm.getBlockNumber() + 1);
        uint24 predicted = ramp.executionFee(id, true);
        assertGt(predicted, 700);
        vm.recordLogs();
        swapNativeInput(key, true, -int256(1e16), "", 1e16);
        assertEq(TemporaryProductAssertions.chargedFee(vm.getRecordedLogs(), address(manager)), predicted);
        assertEq(address(ramp).balance, 0);
        assertEq(address(TemporaryFeeAddress.ofHook(address(ramp))).balance, 0);
        ramp.withdraw(key, -60000, 60000, 1e18, address(this), 0, 0, block.timestamp);
        assertEq(address(ramp).balance, 0);
    }
}
