#!/usr/bin/env python3
"""Fetch real Uniswap v4 Swap events for one pool and save them as a Foundry test fixture.

Usage:
  python3 scripts/fetch_swaps.py --from-block N --blocks 600 [--rpc URL] [--out PATH]

Public data only. Default pool: mainnet ETH/USDC 0.05% (v4). Uses `cast logs` in 100-block chunks
because free RPCs cap log ranges. The fork block for tests is from-block - 1 (state before the window).
"""
import argparse
import json
import subprocess
import sys

POOL_MANAGER = "0x000000000004444c5dc75cB358380D2e3dE08A90"
ETH_USDC_500 = "0x21c67e77068de97969ba93d4aab21826d33ca12bb9f565d8496e8fda8a82ca27"
SWAP_SIG = "Swap(bytes32 indexed,address indexed,int128,int128,uint160,uint128,int24,uint24)"


def signed(word: str, bits: int) -> int:
    v = int(word, 16) & ((1 << bits) - 1)
    return v - (1 << bits) if v >> (bits - 1) else v


def fetch(rpc: str, start: int, end: int, pool: str):
    out = subprocess.run(
        ["cast", "logs", "--rpc-url", rpc, "--from-block", str(start), "--to-block", str(end),
         "--address", POOL_MANAGER, SWAP_SIG, pool, "--json"],
        check=True, capture_output=True, text=True,
    ).stdout
    return json.loads(out or "[]")


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--from-block", type=int, required=True)
    p.add_argument("--blocks", type=int, default=600)
    p.add_argument("--rpc", default="https://eth.drpc.org")
    p.add_argument("--pool", default=ETH_USDC_500)
    p.add_argument("--out", default="contracts/test/fixtures/eth-usdc-500-swaps.json")
    a = p.parse_args()

    rows = []
    start, last = a.from_block, a.from_block + a.blocks - 1
    while start <= last:
        end = min(start + 99, last)
        for log in fetch(a.rpc, start, end, a.pool):
            d = log["data"][2:]
            words = [d[i:i + 64] for i in range(0, len(d), 64)]
            rows.append({
                "block": int(log["blockNumber"], 16),
                "logIndex": int(log["logIndex"], 16),
                "amount0": signed(words[0], 128),
                "amount1": signed(words[1], 128),
                "sqrtPriceX96": int(words[2], 16),
                "liquidity": int(words[3], 16),
                "tick": signed(words[4], 24),
                "fee": int(words[5], 16),
            })
        start = end + 1
    rows.sort(key=lambda r: (r["block"], r["logIndex"]))

    fixture = {
        "pool": a.pool,
        "forkBlock": a.from_block - 1,
        "fromBlock": a.from_block,
        "toBlock": last,
        "count": len(rows),
        # Parallel arrays as decimal strings: easy for vm.parseJson*Array.
        "blocks": [str(r["block"]) for r in rows],
        "amount0": [str(r["amount0"]) for r in rows],
        "amount1": [str(r["amount1"]) for r in rows],
        "sqrtPriceX96": [str(r["sqrtPriceX96"]) for r in rows],
        "liquidity": [str(r["liquidity"]) for r in rows],
        "tick": [str(r["tick"]) for r in rows],
    }
    with open(a.out, "w") as f:
        json.dump(fixture, f, indent=1)
        f.write("\n")
    print(f"wrote {len(rows)} swaps from blocks {a.from_block}..{last} to {a.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
