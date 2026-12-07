#!/usr/bin/env python3
"""Independent arbitrary-precision price EMA reference; deterministic ABI fixture."""
import argparse
import json
import math
import random
from pathlib import Path

E6 = 1_000_000
IMPACT_LIMIT = 10**12


def vector(previous, current, weight):
    sample = current * current
    movement = abs(sample - previous) * weight // E6
    result = previous + movement if sample >= previous else previous - movement
    impact = abs(sample - previous) * E6 // previous
    return [previous % 2**256, previous >> 256, current, weight,
            result % 2**256, result >> 256, min(impact, IMPACT_LIMIT)]


def vectors():
    rng = random.Random(20261102)
    roots = [1, 4295128739, 2**96, 2**128-1, 2**128, 2**160-1]
    cases = []
    for i in range(256):
        a = roots[i % len(roots)] if i < 36 else rng.randrange(1, 2**160)
        b = roots[(i // len(roots)) % len(roots)] if i < 36 else rng.randrange(1, 2**160)
        weight = [1, 500000, 999999, 1000000][i % 4]
        # Include non-square references and both wide-integer carries/borrows.
        previous = a*a + rng.randrange(0, a) if a < 2**160-1 else a*a
        cases.append(vector(previous, b, weight))
    # Non-square EMA references make the integer impact exact at both boundaries.
    for target in [2**32-2, 2**32-1, 2**32, IMPACT_LIMIT-1, IMPACT_LIMIT, IMPACT_LIMIT+1]:
        previous = 2**192 * E6 // (target + E6)
        assert (2**192 - previous) * E6 // previous == target
        cases.append(vector(previous, 2**96, 500000))
    min_root = 4295128739
    max_root = 1461446703485210103287273052203988822378723970341
    cases.append(vector(min_root**2, max_root, 500000))
    cases.append(vector(max_root**2, min_root, 500000))
    return cases


def policy_vectors(rows):
    """Evaluate original policy with UNBOUNDED impact, never the saturated oracle field."""
    rng = random.Random(20261103)
    policies = []
    for i, (low, high, current, alpha, next_low, next_high, _) in enumerate(rows):
        previous = low + (high << 256)
        sample_price = current**2
        impact = abs(sample_price - previous) * E6 // previous
        variance = [0, 10**12, rng.randrange(10**12 + 1)][i % 3]
        beta = [1, 32787, E6][i % 3]
        lower = [1000, 2**32-1, 1][i % 3]
        upper = [3000, 2**32-1, rng.randrange(lower, 2**32)][i % 3]
        multiplier = [0, 2000000, 2**32-1][i % 3]
        threshold = min(upper**2, max(lower**2, variance * multiplier**2 // E6**2))
        sample = min(impact, E6)**2
        movement = abs(sample - variance) * beta // E6
        next_variance = variance + movement if sample >= variance else variance - movement
        above = sample_price > previous
        return_root = [current, math.isqrt(previous), max(1, current // 2), rng.randrange(1, 2**160)][i % 4]
        direction = i % 2 == 0
        return_price = return_root**2
        return_impact = abs(return_price - previous) * E6 // previous
        crossed = (sample_price - previous) * (return_price - previous) <= 0
        for capture in [0, 1, E6]:
            cap = E6
            fee = min(impact * capture // E6, cap) if impact**2 >= threshold else 0
            return_fee = min(return_impact * capture // E6, fee) if (
                direction == above and return_price != previous and (return_price > previous) == above
            ) else 0
            policies.append([low, high, current, 1, alpha, lower, multiplier, beta, upper,
                             capture, cap, variance, next_low, next_high, next_variance,
                             fee, int(above), return_root, int(direction), return_fee, int(crossed)])
    return policies


def encode(rows):
    # Dynamic array of static tuples: offset, length, then each tuple's words.
    return '0x' + ''.join(f'{v:064x}' for v in [32, len(rows), *sum(rows, [])])


def render():
    rows = vectors()
    return json.dumps({'generator': 'script/generate_temporary_fee_vectors.py', 'encoded': encode(rows),
                       'policies': encode(policy_vectors(rows))}, indent=2)+'\n'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    path = Path('test/fixtures/temporary_fee_math.json')
    if args.check:
        if path.read_text() != render(): raise SystemExit('Reference fixture is stale')
        print(f'{len(vectors())} arithmetic vectors and {len(policy_vectors(vectors()))} unbounded-policy vectors verified')
    else:
        path.write_text(render())
