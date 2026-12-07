// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TemporaryFeeMath} from "../../src/v2/fees/TemporaryFeeMath.sol";
import {TemporaryFeeTypes as T} from "../../src/v2/fees/TemporaryFeeTypes.sol";

import {TemporaryFeeMathHarness} from "./helpers/TemporaryFeeMathHarness.sol";

contract TemporaryFeeMathTest is Test {
    TemporaryFeeMathHarness private math;
    TemporaryFeeMath private productionMath;

    function setUp() public {
        math = new TemporaryFeeMathHarness();
        productionMath = new TemporaryFeeMath();
    }

    struct Vector {
        uint256 low;
        uint64 high;
        uint160 current;
        uint32 weight;
        uint256 nextLow;
        uint64 nextHigh;
        uint256 impact;
    }

    function test_pythonBigIntegerVectorsCoverFullPriceWidth() public {
        Vector[] memory rows =
            abi.decode(vm.parseJsonBytes(vm.readFile("test/fixtures/temporary_fee_math.json"), ".encoded"), (Vector[]));
        for (uint256 i; i < rows.length; ++i) {
            Vector memory v = rows[i];
            T.Price memory referencePrice = T.Price(v.low, v.high);
            T.Price memory next = math.priceEma(referencePrice, v.current, v.weight);
            assertEq(next.low, v.nextLow);
            assertEq(next.high, v.nextHigh);
            assertEq(math.impactPips(referencePrice, v.current), v.impact);
        }
    }

    struct PolicyVector {
        T.Price referencePrice;
        uint160 current;
        T.Config config;
        uint64 variance;
        T.Price candidate;
        uint64 candidateVariance;
        uint24 fee;
        bool openAbove;
        uint160 returnPrice;
        bool direction;
        uint24 returnFee;
        bool crossed;
    }

    function test_pythonUnboundedPolicyMatchesSaturatedTransitionWithinGasBudget() public {
        PolicyVector[] memory rows = abi.decode(
            vm.parseJsonBytes(vm.readFile("test/fixtures/temporary_fee_math.json"), ".policies"), (PolicyVector[])
        );
        for (uint256 i; i < rows.length; ++i) {
            PolicyVector memory v = rows[i];
            T.State memory s;
            s.referenceEma = v.referencePrice;
            s.candidateEma = v.referencePrice;
            s.variancePipsSquared = v.variance;
            s.candidateVariance = v.variance;
            s.blockNumber = 1;
            bytes memory input =
                abi.encodeCall(productionMath.transition, (v.config, s, v.current, v.openAbove, uint64(2)));
            (bool ok, bytes memory out) = address(productionMath).staticcall{gas: 200000}(input);
            assertTrue(ok, "unbounded-reference vector exceeded math budget");
            uint24 fee;
            (s, fee) = abi.decode(out, (T.State, uint24));
            assertEq(s.referenceEma.low, v.referencePrice.low);
            assertEq(s.referenceEma.high, v.referencePrice.high);
            assertEq(s.variancePipsSquared, v.variance);
            assertEq(s.candidateEma.low, v.candidate.low);
            assertEq(s.candidateEma.high, v.candidate.high);
            assertEq(s.candidateVariance, v.candidateVariance);
            assertEq(s.blockTempFee, v.fee);
            assertEq(s.openAbove, v.openAbove);
            assertEq(fee, v.fee);
            assertFalse(s.failed);
            (s, fee) = productionMath.transition(v.config, s, v.returnPrice, v.direction, 2);
            assertEq(fee, v.returnFee);
            assertEq(s.crossed, v.crossed);
        }
    }

    function testFuzz_fullTransitionFitsMathGasBudget(uint160 price, uint32 weight, uint32 multiplier, uint64 variance)
        public
        view
    {
        price = uint160(bound(price, 4295128739, type(uint160).max / 2));
        T.Config memory c = config();
        c.emaAlphaE6 = uint32(bound(weight, 1, 1000000));
        c.tempVolMultE6 = multiplier;
        T.State memory state;
        state.referenceEma = math.square(price);
        state.candidateEma = state.referenceEma;
        state.variancePipsSquared = variance;
        state.candidateVariance = variance;
        state.blockNumber = 1;
        state.previousSqrtPriceX96 = price;
        bytes memory input = abi.encodeCall(math.transition, (c, state, price + price / 10, true, uint64(2)));
        (bool success, bytes memory result) = address(productionMath).staticcall{gas: 200000}(input);
        assertTrue(success, "valid wide transition exceeded math gas budget");
        assertEq(result.length, 416);
    }

    function config() private pure returns (T.Config memory) {
        return T.Config(true, 500000, 1000, 2000000, 32787, 3000, 500000, 3000);
    }

    function test_priceEmaIsNotSqrtEma() public view {
        T.Price memory result = math.priceEma(math.square(10), 20, 500000);
        assertEq(result.low, 250); // (100 + 400) / 2; averaging roots would give 225.
        assertEq(result.high, 0);
    }

    function test_compressedRootChangesThresholdAtValidPoolPrices() public view {
        T.Price memory full = math.priceEma(math.square(4295128739), 4295128740, 500000);
        assertEq(full.low, 18448130888878858860);
        uint64 fullImpact = math.impactPips(full, 4297275767);
        uint64 compressedImpact = math.impactPips(math.square(4295128739), 4297275767);
        assertEq(fullImpact, 999);
        assertEq(compressedImpact, 1000);
    }

    function test_varianceFitsAndRoundsTowardPrevious() public view {
        uint32 largest = type(uint32).max;
        uint64 squareLargest = uint64(uint256(largest) * largest);
        assertEq(math.varianceEma(0, largest, 1000000), 1e12);
        assertEq(math.varianceEma(squareLargest, 0, 1000000), 0);
        assertEq(math.varianceEma(1, 0, 500000), 1);
        assertEq(math.varianceEma(0, 1, 500000), 0);
    }

    function test_varianceSampleCapBoundary() public view {
        assertEq(math.varianceEma(0, 999999, 1000000), uint256(999999) * 999999);
        assertEq(math.varianceEma(0, 1000000, 1000000), 1e12);
        assertEq(math.varianceEma(0, 1000001, 1000000), 1e12);
        assertEq(math.varianceEma(0, 2000000, 32787), 32787000000);
    }

    function test_varianceCapDoesNotCapTriggerOrFeeImpact() public view {
        T.Config memory c = config();
        c.tempVolMultE6 = 0;
        c.tempThresholdPips = 2000000;
        c.tempMaxThresholdPips = 2000000;
        c.tempCaptureE6 = 1000;
        c.tempCap = 10000;
        // Price rises from 100 to 400: 300% impact clears a 200% threshold.
        // A small capture avoids fee saturation and exposes accidental impact clamping.
        (T.Price memory candidate, uint64 nextV, uint24 fee, bool up) = math.openBlock(math.square(10), 0, 20, c);
        assertTrue(up);
        assertEq(candidate.low, 250);
        assertEq(nextV, 32787000000);
        assertEq(fee, 3000);
        assertEq(math.surcharge(math.square(10), 20, true, true, fee, c.tempCaptureE6), 3000);
    }

    function test_moreThan100PercentIsSupported() public view {
        assertEq(math.impactPips(math.square(100), 200), 3000000);
        assertEq(math.impactPips(math.square(200), 100), 750000);
    }

    function test_impactBoundariesAreExactUntilPolicySaturation() public view {
        uint256[6] memory targets =
            [uint256(type(uint32).max) - 1, type(uint32).max, uint256(type(uint32).max) + 1, 1e12 - 1, 1e12, 1e12 + 1];
        for (uint256 i; i < targets.length; ++i) {
            T.Price memory referencePrice = T.Price((uint256(1) << 192) * 1000000 / (targets[i] + 1000000), 0);
            assertEq(math.impactPips(referencePrice, uint160(1) << 96), targets[i] > 1e12 ? 1e12 : targets[i]);
        }
        assertEq(math.impactPips(math.square(1), type(uint160).max), 1e12);
    }

    function test_extremeImpactKeepsDirectionCurrentLimitAndFullPriceEma() public view {
        T.Config memory c = config();
        c.tempThresholdPips = type(uint32).max;
        c.tempMaxThresholdPips = type(uint32).max;
        c.tempCaptureE6 = 1;
        c.tempCap = 1000000;
        T.Price memory referencePrice = math.square(uint160(1) << 96);
        uint160 highPrice = uint160(uint256(70) << 96);
        (T.Price memory candidate, uint64 variance, uint24 fee, bool above) =
            math.openBlock(referencePrice, 0, highPrice, c);
        assertEq(fee, 4899, "must not clamp to uint32 or force tempCap");
        assertEq(candidate.low, uint256(4901) << 191);
        assertEq(variance, 32787000000);
        assertTrue(above);
        assertEq(math.surcharge(referencePrice, uint160(uint256(2) << 96), true, true, fee, 1), 3);
        assertEq(math.surcharge(referencePrice, highPrice, false, true, fee, 1), 0);
        assertEq(math.surcharge(referencePrice, uint160(1) << 96, true, true, fee, 1), 0);
        assertEq(math.surcharge(referencePrice, uint160(1) << 95, false, true, fee, 1), 0);
        assertTrue(math.touched(referencePrice, highPrice, uint160(1) << 95));
        assertEq(math.surcharge(referencePrice, highPrice, true, true, fee, 1), fee);
    }

    function test_invalidPricesStillRevert() public {
        vm.expectRevert(TemporaryFeeMath.InvalidPrice.selector);
        math.impactPips(T.Price(0, 0), 1);
        vm.expectRevert(TemporaryFeeMath.InvalidPrice.selector);
        math.impactPips(T.Price(1, 0), 0);
    }

    function test_thresholdUsesPreviousVarianceAndIncludesEquality() public view {
        T.Config memory c = config();
        c.tempVolMultE6 = 0;
        c.tempThresholdPips = 210000;
        c.tempMaxThresholdPips = 210000;
        (, uint64 nextV, uint24 fee, bool up) = math.openBlock(math.square(100), 0, 110, c);
        assertTrue(up);
        assertEq(fee, 3000);
        assertEq(nextV, uint64(uint256(210000) * 210000 * 32787 / 1000000));
        c.tempThresholdPips++;
        c.tempMaxThresholdPips++;
        (,, fee,) = math.openBlock(math.square(100), 0, 110, c);
        assertEq(fee, 0);
    }

    function test_dynamicThresholdIsClamped() public view {
        T.Config memory c = config();
        // sqrt 100000 -> 100100 gives 2001 pips displacement, between L and U.
        (,, uint24 fee,) = math.openBlock(math.square(100000), 0, 100100, c);
        assertEq(fee, 1000);
        (,, fee,) = math.openBlock(math.square(100000), type(uint64).max, 100100, c);
        assertEq(fee, 0);
        (,, fee,) = math.openBlock(math.square(100000), type(uint64).max, 100200, c);
        assertEq(fee, 2002); // 4004 pips clears U=3000 despite maximal previous variance.
    }

    function test_directionEqualityAndReturnToOriginalSide() public view {
        T.Price memory p = math.square(100000);
        assertEq(math.surcharge(p, 100100, true, true, 3000, 500000), 1000);
        assertEq(math.surcharge(p, 100100, false, true, 3000, 500000), 0);
        assertEq(math.surcharge(p, 100000, true, true, 3000, 500000), 0);
        assertEq(math.surcharge(p, 99900, true, true, 3000, 500000), 0);
        assertTrue(math.touched(p, 100100, 99900));
        assertEq(math.surcharge(p, 100100, true, true, 3000, 500000), 1000);
        assertEq(math.surcharge(p, 99900, false, false, 3000, 500000), 999);
        assertTrue(math.touched(p, 99900, 100000));
        assertFalse(math.touched(p, 100100, 100200));
    }

    function test_extremeSquareAndConvexUpdateDoNotTruncate() public view {
        uint160 largest = type(uint160).max;
        T.Price memory p = math.square(largest);
        assertEq(p.high, type(uint64).max);
        assertEq(p.low, type(uint256).max - (uint256(1) << 161) + 2);
        T.Price memory result = math.priceEma(p, 1, 1000000);
        assertEq(result.high, 0);
        assertEq(result.low, 1);
        result = math.priceEma(math.square(1), largest, 1000000);
        assertEq(result.high, p.high);
        assertEq(result.low, p.low);
    }

    function testFuzz_emaAgreesWithSingleWordReference(uint128 a, uint128 b, uint32 weight) public view {
        if (a == 0) a = 1;
        if (b == 0) b = 1;
        weight = uint32(bound(weight, 1, 1000000));
        uint256 pa = uint256(a) * a;
        uint256 pb = uint256(b) * b;
        uint256 delta = pa > pb ? pa - pb : pb - pa;
        // Quotient/remainder form is independent of the production multiword multiply/divide.
        uint256 movement = (delta / 1000000) * weight + (delta % 1000000) * weight / 1000000;
        uint256 expected = pa > pb ? pa - movement : pa + movement;
        T.Price memory result = math.priceEma(math.square(a), b, weight);
        assertEq(result.high, 0);
        assertEq(result.low, expected);
    }

    function testFuzz_varianceRemainsBetweenOldAndSample(uint64 previous, uint64 impact, uint32 weight) public view {
        weight = uint32(bound(weight, 1, 1000000));
        uint256 d = impact > 1000000 ? 1000000 : impact;
        uint256 sample = d * d;
        uint256 result = math.varianceEma(previous, impact, weight);
        assertGe(result, sample > previous ? previous : sample);
        assertLe(result, sample > previous ? sample : previous);
    }
}
