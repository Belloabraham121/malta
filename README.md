# Malta

**Any bot can manage your Uniswap v4 liquidity. None of them can break your rules. Managers get paid only for fees they really earned.**

Malta is a Uniswap v4 hook system for active, curated liquidity (UHI11 Hookathon: *Active Management & Curation*).

> ⚠️ Hackathon build. **Not audited.** Do not use real funds.

## What it does

| Part | What it is |
| --- | --- |
| **MaltaHook** | Watches every swap. Keeps a fee heatmap per price bucket and a TWAP. Scores pretend positions ("ghosts") with no money in them. Holds no tokens, returns no deltas, never changes a swap. |
| **Shadow Score** | A manager proves skill on live swaps with ghosts before anyone deposits. |
| **MaltaVault + RuleBox** | Depositors hold shares. A manager or bot only *proposes* moves (shift, resize, migrate, exit). The vault checks the depositor's rules: cooldown, moves per day, range width, TWAP-limited swaps, stop-loss vs holding. Withdraw is never blocked. |
| **MaltaRegistry** | Managers register and bond. Every 7 days the vault is compared with "just holding" at the TWAP: if it beats holding, the manager is paid in shares from fees earned; if not, the bond pays depositors. |
| **MaltaRouter** | Switch vaults in one transaction without selling. |
| **Brains** | Rules engine → fast "System 1" model → slower LLM (both on OpenRouter), only when needed. Brains propose; the contracts decide. |
| **Malta CLI** | Interactive terminal app: set up in three commands, watch decisions, chat ("why did you hold?"), confirm every manual move. |
| **Malta Watch** | Local web view: price and range, race vs hold, fee heatmap, live decision feed. |

## Run it on a mainnet fork

Needs [Foundry](https://book.getfoundry.sh) (forge, anvil), Node 22+, and an archive RPC (the free `https://eth.drpc.org` works).

```bash
git clone --recurse-submodules https://github.com/Belloabraham121/malta && cd malta
npm install
cp .env.example .env          # optional: MAINNET_RPC, OPENROUTER_API_KEY
(cd contracts && forge build)

npm run malta                 # then type:
#   /init fork                 mainnet fork, Malta deployed, pools seeded like the real ETH/USDC pool
#   /vault new balanced        become a manager, open a vault
#   /deposit 20000 10          deposit USDC and WETH
#   /replay 175                replay real ETH/USDC swaps; the agent decides every block
#   /explain why did you shift?
```

In another terminal: `npm run watch` and open <http://127.0.0.1:7456>.

Demo with the real models (records answers), then replay it exactly with no network:

```bash
npx tsx scripts/demo.ts record
npx tsx scripts/demo.ts replay
```

## Tests

```bash
bash scripts/check.sh          # Solidity (fmt, build, tests, solhint, slither) + TypeScript (typecheck, unit tests)
bash scripts/check.sh --ci     # + 10k fuzz runs, mainnet-fork TS tests and live model tests
```

Every Solidity and TypeScript layer is tested on a mainnet fork against the real v4 PoolManager, real USDC and WETH, and 175 real swaps from the ETH/USDC 0.05% pool.

## Layout

```
contracts/        Foundry: MaltaHook, MaltaVault, RuleBox, MaltaRegistry, MaltaRouter, Deploy script, tests
packages/sdk      typed client (viem)
packages/sim      mainnet fork, real swap replay, baselines
packages/brain    rules, OpenRouter fast and slow brains, decision pipe
packages/agent    agent loop, decision log, localhost feed
packages/cli      Malta CLI
packages/watch    Malta Watch
```

## Security

- Keys live only in `.env` (git-ignored). Strategy files that contain anything like a key are refused.
- The agent key can only propose moves. Rules can only be tightened. The admin can change registry limits only behind a 2-day timelock and can never move funds.
- Everything local binds to `127.0.0.1` only.

License: MIT.
