#!/usr/bin/env python3
"""Independent integer oracle and readable scenarios; no production/harness calls."""
import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
Q96 = 1 << 96
E6 = 1_000_000


def simulate(points, k):
    ema = candidate = variance = candidate_v = previous = block = budget = 0
    crossed = above = False
    rows = []
    for height, root_units, direction in points:
        q = 10 * Q96 * root_units // 10000
        price = q * q
        if not ema:
            ema = candidate = price
            block = height
        else:
            crossed |= (previous * previous - ema) * (price - ema) <= 0
            if height != block:
                if not crossed:
                    ema = candidate
                variance = candidate_v
                impact = abs(price - ema) * E6 // ema
                threshold = max(1000**2, min(3000**2, variance * k * k // E6**2))
                budget = min(impact * 500000 // E6, 10000) if impact**2 >= threshold else 0
                above = price > ema
                delta = abs(price - ema) * 500000 // E6
                candidate = ema + delta if price >= ema else ema - delta
                sample = min(impact, E6)**2
                movement = abs(sample - variance) * 32787 // E6
                candidate_v = variance + movement if sample >= variance else variance - movement
                block, crossed = height, False
        impact = abs(price - ema) * E6 // ema
        threshold = max(1000**2, min(3000**2, variance * k * k // E6**2))
        fee = min(impact // 2, budget) if direction == above and price != ema and (price > ema) == above else 0
        previous = q
        rows.append([height, q, int(direction), ema % (1 << 256), ema >> 256,
                     variance, candidate % (1 << 256), candidate >> 256, candidate_v,
                     budget, int(above), int(crossed), fee, impact, threshold])
    return rows


def render():
    trend = [(i + 1, q, True) for i, q in enumerate([10000,10020,10040,10042,10050,10055,10200,10210,10212,10213])]
    crossing = [(1,10000,True),(2,10050,True),(2,10020,True),(2,10020,False),
                (2,10000,True),(2,9990,False),(2,10050,True),(3,10060,True),
                (20,10070,True),(21,10300,True),(21,10500,True),(21,10310,True)]
    decay = [(1,10000,True),(2,10300,True)] + [(i,10300,True) for i in range(3,241)]
    scenarios = [("trend_dynamic",trend,2000000),("trend_fixed",trend,0),
                 ("crossing",crossing,2000000),("decay",decay,2000000)]
    data, sections = {}, []
    for name, points, k in scenarios:
        rows = simulate(points,k)
        words = [32,len(rows)] + [x for row in rows for x in row]
        data[name] = {"k": k,"rows":rows,"encoded":"0x"+"".join(f"{x:064x}" for x in words)}
        sections += [f"### {name}（k={k // E6}）", "", "| 步骤 | 区块 | 价格 | 方向 | 已确认 EMA | 候选 EMA | 旧 v | 候选 v | 偏离 bp | 门槛 bp≈ | 本块额度 bp | 本笔 Temp bp | 曾触线 |", "|---:|---:|---:|:---:|---:|---:|---:|---:|---:|---:|---:|---:|:---:|"]
        for n,r in enumerate(rows,1):
            if name == "decay" and n not in [1,2,3,4,5,10,20,30,40,50,60,70,80,84,120,160,200,240]:
                continue
            b,q,d,lo,hi,v,cl,ch,cv,cap,up,cross,fee,impact,threshold = r
            sections.append(f"| {n} | {b} | {q*q/2**192:.6f} | {'降价' if d else '涨价'} | {(lo+(hi<<256))/2**192:.6f} | {(cl+(ch<<256))/2**192:.6f} | {v} | {cv} | {impact/100:.2f} | {threshold**0.5/100:.4f} | {cap/100:.2f} | {fee/100:.2f} | {'是' if cross else '否'} |")
        sections += [""]
    return json.dumps(data,indent=2)+"\n", "\n".join(sections)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    fixture, _ = render()
    path = ROOT / 'test/fixtures/temporary_fee_scenarios.json'
    if args.check:
        assert path.read_text() == fixture, f'Stale: {path}'
    else:
        path.write_text(fixture)
    print('Verified 272 transitions across 4 scenarios' if args.check else 'Generated scenario fixture')


if __name__ == '__main__':
    main()
