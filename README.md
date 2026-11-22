# agent-os-dex-contracts

The on-chain layer of the AgentOS DEX gateway: users call **AgentOSRouter**,
the Router takes the AgentOS fee in the sell token, and **AgentOSExecutor**
runs an aggregator's calldata (0x first; more can be added without a
redeploy).

The AgentOS DEX gateway quotes the aggregators with the Executor as taker and
recipient, and hands users a transaction that calls the Router. This README
covers what you need to work on the contracts themselves.

**Deployed on Base and Robinhood Chain. Not audited.**

## Deployments

Deployed 2026-11-18 with `script/Deploy.s.sol`; every contract is verified on
Etherscan. The Router and Executor sit at the same address on both chains.

| Contract | Base (8453) | Robinhood Chain (4663) |
|---|---|---|
| `AgentOSRouter` (`AGGREGATOR_ROUTER`) | [`0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c`](https://basescan.org/address/0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c) | [`0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c`](https://robin.etherscan.io/address/0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c) |
| `AgentOSExecutor` (`AGGREGATOR_EXECUTOR`) | [`0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6`](https://basescan.org/address/0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6) | [`0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6`](https://robin.etherscan.io/address/0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6) |
| `AgentOSWrapAdapter` | [`0x46b4f62A68F2Ee289215735F19d4f0e09802Cf66`](https://basescan.org/address/0x46b4f62A68F2Ee289215735F19d4f0e09802Cf66) | [`0x4695326b3B2012b0BBF50843D97F1D5A325A912d`](https://robin.etherscan.io/address/0x4695326b3B2012b0BBF50843D97F1D5A325A912d) |

Configuration at deploy, the same on both chains:

| Setting | Value |
|---|---|
| Owner | Safe `0xA14c94Ff5dd3C5c645c9c32c12b512C17579334D` (2 of 3) |
| Fee recipient | `0xdB79578522d2397341954831911b71712136282c` |
| Fee | 20 bps |
| Guardian | not set |
| Sources | `0x` → AllowanceHolder `0x0000000000001fF3684f28c67538d4D072C22734`; `wrap` → that chain's `AgentOSWrapAdapter`; `uniswap` and `uniswap-native`, added 2026-11-20 (see [Uniswap](#uniswap)); `okx`, added 2026-11-22 (see [OKX](#okx)) |

The constructor arguments the CREATE2 addresses are built from were the
deployer `0x335d21a7627Ee4752E66F9b8f7BD49be102C82d8` as initial owner, the fee
recipient above and 20 bps. A redeploy with other values lands elsewhere.

## Contracts

| Contract | Role |
|---|---|
| `src/AgentOSRouter.sol` | What users approve and call. Takes the fee, hands the rest to the Executor, and reverts unless the recipient's balance grew by at least `minAmountOut`. Only ever moves tokens with `transferFrom(msg.sender, …)`. Owns the fee, the fee recipient, the guardian and the pause switch. |
| `src/AgentOSExecutor.sol` | The only contract that runs calldata it did not write. Holds no approvals, is callable only by the Router, and clears every allowance it grants before returning. Keeps the registry of aggregator sources. Deployed by the Router's constructor. |
| `src/AgentOSWrapAdapter.sol` | The `wrap` source: WETH9 `deposit()` / `withdraw(uint256)`, with `withdraw` pulling by `transferFrom` so it can take only what was approved for that swap. |

All three are immutable — no proxy, no upgrade.

### What the owner can do

| Change | Call | Who |
|---|---|---|
| Fee, 0–100 bps (hard cap) | `Router.setFee` | owner |
| Fee recipient | `Router.setFeeRecipient` | owner |
| Add an aggregator | `Executor.addSource(id, callTo, approveTo, selectors)` | owner |
| Switch an aggregator off / back on | `Executor.disableSource(id)` / `Executor.enableSource(id)` | owner or guardian / owner |
| Remove an aggregator for good | `Executor.removeSource(id)` | owner |
| Pause / unpause swaps | `Router.pause` / `Router.unpause` | owner or guardian / owner |
| Guardian | `Router.setGuardian` | owner |
| Recover a stray balance | `Executor.rescue` | owner |
| Ownership (two-step) | `Router.transferOwnership` → `acceptOwnership` | owner |

The Executor has no owner of its own; it reads the Router's. A source id is
written once: it can be disabled and re-enabled, or removed for good, but
never edited or reused.

### Two rules for registering a source

Break either one and a swap that pays no fee becomes possible.

1. **The payout address must be bound in the calldata.** The gateway quotes
   each aggregator with the Executor as taker and recipient, so calldata
   replayed outside the Router pays the Executor, not the replayer. An entry
   point that pays `msg.sender` cannot be a source.
2. **No registered selector may spend its caller's balance without an
   allowance.** WETH9's `withdraw`, an ERC-4626 `redeem`, a token's own
   `transfer` or `burn` all do. The Executor protects what it holds by
   granting an allowance of exactly `amountIn` of the sell token; a function
   that needs no allowance walks around that. Wrap such a function in an
   adapter that pulls with `transferFrom`, as `AgentOSWrapAdapter` does.

### Uniswap

Registered by the Safe on both chains on 2026-11-20. The Uniswap Trading API,
asked for its approve-then-swap flow (`x-permit2-disabled: true`), answers
with one of two entry points, so Uniswap is two sources:

| Source id | `callTo` | `approveTo` | Selector | Used for |
|---|---|---|---|---|
| `uniswap` | SwapProxy `0x02E5be68D46DAc0B524905bfF209cf47EE6dB2a9` | the same | `0x2894adf9` `execute(address,address,uint256,bytes,bytes[],uint256)` | selling an ERC-20 |
| `uniswap-native` | that chain's Universal Router | none (`address(0)`) | `0x3593564c` `execute(bytes,bytes[],uint256)` | selling the native coin |

SwapProxy is at the same address on both chains. The Universal Router is not:
`0xd6145b2D3F379919E8CdEda7B97e37c4b2Ca9c40` on Base,
`0x204FAca1764B154221e35c0d20aBb3c525710498` on Robinhood Chain.

Against the two rules above: Uniswap writes the swapper's address into the
calldata as the recipient on both entry points, so a replay pays the Executor;
SwapProxy takes its caller's tokens with `transferFrom` and has no other
function; and the Universal Router can take a caller's tokens only through
Permit2, which the Executor never approves and cannot sign for.
`test/fork/UniswapFork.t.sol` runs each of these against the live contracts.

`script/safe/add-uniswap-sources.*.json` is the Safe Transaction Builder batch
that registered both sources on each chain.

### OKX

Registered by the Safe on both chains on 2026-11-22, with
`script/safe/add-okx-source.*.json` (the Safe Transaction Builder batch for
each chain; on Robinhood Chain in
`0xf69d67560c6b92053eb9890bf92a0960249af8a2a853a304658587d8a7e9f272`). Read
back from `Executor.getSource("okx")` on both: active, `dagSwapTo` allowed,
`dagSwapByOrderId` not. OKX is one source per chain:

| Source id | `callTo` | `approveTo` | Selector |
|---|---|---|---|
| `okx` | that chain's OKX DexRouter | that chain's OKX TokenApprove | `0x0c307f76` `dagSwapTo(uint256,address,(uint256,address,uint256,uint256,uint256),(address[],address[],uint256[],bytes[],uint256)[])` |

| | Base (8453) | Robinhood Chain (4663) |
|---|---|---|
| DexRouter | `0x67d03631FE51B741C0C00c4E16eb662AC84381df` | `0x6e2A35A7AD683cF634D91492d73bb7FF774c6919` |
| TokenApprove | `0x57df6092665eb6058DE53939612413ff4B09114E` | `0x42170295F1173c9e5874ea9d00c6d137E1a4f53d` |

Both are what OKX's API named on 2026-11-22: the router is `tx.to` of
`/api/v6/dex/aggregator/swap`, the allowance target is
`dexTokenApproveAddress` of `/api/v6/dex/aggregator/supported/chain`. The
router pulls the input through TokenApprove, so the allowance goes there and
not to the router.

The gateway asks OKX with the Executor as both `userWalletAddress` and
`swapReceiverAddress`, and with no `feePercent`:

- `userWalletAddress` is the address that calls the OKX router. OKX requires
  an integrator that reaches its router through a contract to pass that
  contract, not the end user's wallet: the swap is built for its caller. Here
  the caller is the Executor, always.
- `swapReceiverAddress` is what makes the API answer with `dagSwapTo`, which
  carries its payee in the calldata. Without it the answer is
  `dagSwapByOrderId`, which pays `msg.sender`.

Against the two rules above: `dagSwapTo` is the only selector registered, and
the gateway wraps it only when the receiver in the calldata is the Executor,
so a replay pays the Executor; `dagSwapByOrderId` is not registered and the
Executor refuses it. The DexRouter takes its caller's tokens through
TokenApprove's `transferFrom` (or through Permit2, which the Executor never
approves), so what it can reach is the allowance of that swap.
`test/fork/OkxFork.t.sol` runs each of these against the live contracts.

The DexRouter is not a proxy: a new OKX router is a new address. When OKX
replaces one, its API starts naming the new address, the gateway stops
wrapping OKX answers on that chain (it checks `tx.to` against the router
registered here), and the new router is registered under a new id, since
`okx` can never be edited. OKX has announced a security upgrade of its EVM
routers; whether it moves these addresses is not known yet.

## Working on it

Requires Foundry **1.5.1 or newer**: the fork tests execute the live 0x
Settler, which uses Osaka opcodes that older releases cannot run.

```bash
git submodule update --init --recursive
forge build
forge test
```

`forge test` runs 77 unit tests and 7 invariants and needs no network. The 43
fork tests skip unless an RPC is given:

```bash
FOUNDRY_PROFILE=fork \
  FORK_RPC_8453=https://mainnet.base.org \
  FORK_RPC_4663=https://rpc.mainnet.chain.robinhood.com \
  UNISWAP_API_KEY=<key> \
  OKX_API_KEY=<key> OKX_API_SECRET=<secret> OKX_API_PASSPHRASE=<passphrase> \
  forge test --match-path 'test/fork/*'
```

They swap through the contracts on a fork of each chain with a quote fetched
live for every swap. The `fork` profile turns on `ffi` for the three scripts
that fetch them; the default profile never runs a subprocess.

- `test/fork/ZeroExFork.t.sol` (14 tests) quotes 0x with `test/fork/quote.sh`
  — from 0x directly when `ZEROX_API_KEY` is set, otherwise through the public
  gateway.
- `test/fork/UniswapFork.t.sol` (15 tests) quotes the Uniswap Trading API with
  `test/fork/uniswap-quote.sh` and skips without `UNISWAP_API_KEY`. It
  registers Uniswap the way it has to be registered on-chain, as two sources
  (see [Uniswap](#uniswap)), and on Robinhood Chain also buys and sells a
  stock token, which 0x does not trade.
- `test/fork/OkxFork.t.sol` (14 tests) asks the OKX DEX API for a swap with
  `test/fork/okx-quote.sh` and skips without the three `OKX_API_*`
  credentials. It registers OKX the way the Safe batch does (see
  [OKX](#okx)) and checks every answer the way the gateway does before
  wrapping it.

All three route through third-party pools and some cannot run under forge on
Robinhood Chain (an Arbitrum Orbit chain), so a swap that fails inside the
route is re-quoted up to four times before it counts as a failure; on the
later attempts the Uniswap tests ask for v2 and v3 pools only and the OKX
tests leave the RFQ makers out.

`foundry.toml` pins the compiler, EVM target, optimizer and metadata settings
on purpose. The Router is deployed through CREATE2, so its address is a hash
of its bytecode; change any of them and the address changes.

## Deploying

Run this yourself, with your own key. Nothing here is automated.

Copy `.env.example` to `.env` and fill it in; it lists every variable the
deploy, the verification and the fork tests use. `.env` is git-ignored.

1. **Dry run on each chain** — prints the addresses and sends nothing:

   ```bash
   AGGREGATOR_OWNER=<deployer EOA> AGGREGATOR_FEE_RECIPIENT=<address> \
     forge script script/Deploy.s.sol --rpc-url <rpc> --sender <deployer EOA>
   ```

   The Router and Executor addresses must come out identical on every chain.
   They depend on the salt, the bytecode and the three constructor arguments
   (owner, fee recipient, fee), so use the same three everywhere.
   `AGGREGATOR_FEE_BPS` is optional and defaults to 20.

2. **Broadcast**: the same command plus `--broadcast --account <keystore>`.
   The script deploys the Router (which deploys the Executor) and the wrap
   adapter, then registers the `0x` and `wrap` sources. The broadcaster must
   be `AGGREGATOR_OWNER`. The adapter's address differs per chain — it is
   built around that chain's WETH — and nothing depends on it.

   The script can be run again: it skips a contract that is already at its
   expected address and a source that is already registered. That covers a
   run that stopped half way, and someone else having deployed the same
   bytecode with the same salt first — the Router then exists at the expected
   address with you as owner.

3. **Verify** all three contracts on Etherscan. One `ETHERSCAN_API_KEY`
   (Etherscan API v2) covers both chains.

   On Base, adding `--verify --etherscan-api-key $ETHERSCAN_API_KEY` to the
   broadcast verifies everything in the same run.

   Foundry 1.5.1 has no Etherscan URL for Robinhood Chain, and its `custom`
   verifier does not pass the key the way Etherscan expects. Verify each
   contract on its own with the key in the URL:

   ```bash
   forge verify-contract --chain 4663 --verifier custom \
     --verifier-url "https://api.etherscan.io/v2/api?chainid=4663&apikey=$ETHERSCAN_API_KEY" \
     --verifier-api-key "$ETHERSCAN_API_KEY" --watch \
     <address> src/AgentOSRouter.sol:AgentOSRouter \
     --constructor-args $(cast abi-encode "f(address,address,uint16)" <owner> <fee recipient> <fee bps>)
   ```

   The Executor's constructor argument is the Router's address, the
   adapter's is the chain's WETH.

4. **Hand ownership to a Safe**: `transferOwnership(safe)` from the deployer,
   then `acceptOwnership()` from the Safe. Optionally `setGuardian(hot key)`.

5. **Tell the gateway**: set `AGGREGATOR_ROUTER` and `AGGREGATOR_EXECUTOR`
   there, then switch a chain on with `CONTRACT_MODE_CHAINS`.

Chains wired into the script: Base (8453) and Robinhood Chain (4663). Both
have 0x AllowanceHolder at `0x0000000000001fF3684f28c67538d4D072C22734` and
the deterministic CREATE2 deployer at
`0x4e59b44847b379578588920cA78FbF26c0B4956C`.

## Known limits

- Tokens that tax every transfer revert in the Router when sold
  (`InsufficientInput`); the gateway routes them around it. Bought, they work
  when the aggregator pays the recipient directly, which the gateway asks for.
  Tokens taxed only on the hop through the pool work in both directions: the
  Router's own hops are plain transfers.
- A fee recipient that cannot receive ETH, or is blacklisted by a token,
  reverts the swaps that would pay it. `setFeeRecipient` fixes it.
- A recipient or refund receiver that rejects ETH reverts its own swap.
- A compromised guardian can pause swaps and disable sources until the owner
  replaces it and turns them back on. It cannot remove a source; only the
  owner can, and a removed id is gone for good.
- Nothing sent to the Router by mistake can be recovered; it has no rescue
  function by design.
- Tokens that revert on `approve(spender, 0)` cannot be sold through a source
  that needs an allowance.
- Below `10000 / feeBps` base units the fee rounds down to zero.
- `Swapped` events are not proof of volume: anyone can emit one with a token
  of their own making.

## License

[MIT](LICENSE)
