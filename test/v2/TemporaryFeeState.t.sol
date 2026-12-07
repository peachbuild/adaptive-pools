// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TemporaryFeeMath} from "../../src/v2/fees/TemporaryFeeMath.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";

import {TemporaryFeeMathHarness} from "./helpers/TemporaryFeeMathHarness.sol";

contract TemporaryFeeStateTest is Test {
    TemporaryFeeMathHarness private math = new TemporaryFeeMathHarness();

    function config() private pure returns (T.Config memory) {
        return T.Config(true, 500000, 1000, 0, 32787, 3000, 500000, 3000);
    }

    function seeded() private view returns (T.State memory s) {
        (s,) = math.transition(config(), s, 100000, false, 1);
        (s,) = math.transition(config(), s, 101000, false, 2);
    }

    function test_pendingLastSwapEqualityFreezesEmaAndCommitsVariance() public view {
        T.State memory s = seeded();
        assertEq(s.referenceEma.low, 10000000000);
        assertGt(s.candidateEma.low, s.referenceEma.low);
        uint64 expectedVariance = s.candidateVariance;
        (s,) = math.transition(config(), s, 100000, true, 50);
        assertEq(s.referenceEma.low, 10000000000);
        assertEq(s.variancePipsSquared, expectedVariance);
        assertEq(s.blockNumber, 50);
    }

    function test_crossingIsStickyButReturningToOriginalSideChargesAgain() public view {
        T.State memory s = seeded();
        uint24 fee;
        (s, fee) = math.transition(config(), s, 99000, false, 2);
        assertTrue(s.crossed);
        assertEq(fee, 0);
        (s, fee) = math.transition(config(), s, 101000, true, 2);
        assertTrue(s.crossed);
        assertEq(fee, 3000);
        (s, fee) = math.transition(config(), s, 100001, true, 2);
        assertEq(fee, 10, "current deviation limits the block surcharge");
    }

    function test_noCrossingCommitsOnlyOnceDespiteEmptyBlocks() public view {
        T.State memory s = seeded();
        uint256 expectedEma = s.candidateEma.low;
        uint64 expectedVariance = s.candidateVariance;
        (s,) = math.transition(config(), s, 101000, true, 100);
        assertEq(s.referenceEma.low, expectedEma);
        assertEq(s.variancePipsSquared, expectedVariance);
    }

    function test_failureDiscardsCandidateAndDoesNotInventCrossings() public view {
        T.State memory s = seeded();
        s.failed = true;
        s.crossed = true;
        s.previousSqrtPriceX96 = 99000;
        uint256 oldEma = s.referenceEma.low;
        uint64 oldVariance = s.variancePipsSquared;
        uint24 fee;
        (s, fee) = math.transition(config(), s, 101000, true, 3);
        assertEq(s.referenceEma.low, oldEma);
        assertEq(s.variancePipsSquared, oldVariance);
        assertFalse(s.crossed);
        assertFalse(s.failed);
        assertGt(fee, 0);
    }

    function test_untriggeredBlockDoesNotReopenOnLaterPriceMovement() public view {
        T.State memory s;
        (s,) = math.transition(config(), s, 100000, false, 1);
        (s,) = math.transition(config(), s, 100010, false, 2);
        uint64 candidateVariance = s.candidateVariance;
        uint256 candidatePrice = s.candidateEma.low;
        uint24 fee;
        (s, fee) = math.transition(config(), s, 101000, true, 2);
        assertEq(fee, 0);
        assertEq(s.blockTempFee, 0);
        assertEq(s.candidateVariance, candidateVariance);
        assertEq(s.candidateEma.low, candidatePrice);
    }

    function testFuzz_quotesAndAdvancementHaveIdenticalFee(uint160 input, bool direction) public view {
        uint160 price = uint160(bound(input, 99000, 102000));
        T.State memory initial = seeded();
        (T.State memory next, uint24 predicted) = math.transition(config(), initial, price, direction, 3);
        (T.State memory afterPreview, uint24 observed) = math.transition(config(), next, price, direction, 3);
        assertEq(predicted, observed);
        assertEq(next.referenceEma.low, afterPreview.referenceEma.low);
        assertEq(next.variancePipsSquared, afterPreview.variancePipsSquared);
    }
}
