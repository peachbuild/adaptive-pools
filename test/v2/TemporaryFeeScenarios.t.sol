// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TemporaryFeeMath} from "../../src/v2/fees/TemporaryFeeMath.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";

/// @notice Exact continuous traces from an independent Python integer oracle.
contract TemporaryFeeScenariosTest is Test {
    TemporaryFeeMath private math = new TemporaryFeeMath();

    function runScenario(string memory name, uint32 multiplier) private view {
        string memory fixture = vm.readFile("test/fixtures/temporary_fee_scenarios.json");
        uint256[15][] memory rows =
            abi.decode(vm.parseJsonBytes(fixture, string.concat(".", name, ".encoded")), (uint256[15][]));
        T.Config memory config = T.Config(true, 500000, 1000, multiplier, 32787, 3000, 500000, 10000);
        T.State memory state;
        for (uint256 i; i < rows.length; ++i) {
            uint256[15] memory r = rows[i];
            uint24 fee;
            (state, fee) = math.transition(config, state, uint160(r[1]), r[2] == 1, uint64(r[0]));
            assertEq(state.referenceEma.low, r[3], "reference low");
            assertEq(state.referenceEma.high, r[4], "reference high");
            assertEq(state.variancePipsSquared, r[5], "confirmed variance");
            assertEq(state.candidateEma.low, r[6], "candidate low");
            assertEq(state.candidateEma.high, r[7], "candidate high");
            assertEq(state.candidateVariance, r[8], "candidate variance");
            assertEq(state.blockTempFee, r[9], "block ceiling");
            assertEq(state.openAbove, r[10] == 1, "opening side");
            assertEq(state.crossed, r[11] == 1, "sticky crossing");
            assertEq(fee, r[12], "charged fee");
            assertEq(state.blockNumber, r[0]);
            assertEq(state.previousSqrtPriceX96, r[1]);
            assertFalse(state.failed);
            (, uint24 preview) = math.transition(config, state, uint160(r[1]), r[2] == 1, uint64(r[0]));
            assertEq(preview, fee, "advance followed by preview must agree");
        }
    }

    function test_continuousEmaDynamicDefaultParameters() public view {
        runScenario("trend_dynamic", 2000000);
    }

    function test_sameContinuousPathFixedThreshold() public view {
        runScenario("trend_fixed", 0);
    }

    function test_crossingReturnEmptyBlocksAndHundredBpCap() public view {
        runScenario("crossing", 2000000);
    }

    function test_twoHundredFortyActiveBlocksVarianceDecay() public view {
        runScenario("decay", 2000000);
    }
}
