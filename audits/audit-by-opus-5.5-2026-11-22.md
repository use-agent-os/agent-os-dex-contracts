# AgentOS DEX Contracts — Security Audit

- **Reviewer:** Claude Opus 5.5
- **Date:** 2026-11-22
- **Revision:** `6b332f9` (`main` after PR #6). The three contracts in scope have not changed since `149ab85`, which is the code the 2026-11-18 reports verified as fixed.
- **Scope:** [`AgentOSRouter.sol`](../src/AgentOSRouter.sol), [`AgentOSExecutor.sol`](../src/AgentOSExecutor.sol), [`AgentOSWrapAdapter.sol`](../src/AgentOSWrapAdapter.sol). Also reviewed: [`script/Deploy.s.sol`](../script/Deploy.s.sol), the six Safe batches in [`script/safe/`](../script/safe/), `foundry.toml`, and the live configuration on Base (8453), Robinhood Chain (4663) and Arbitrum One (42161).
- **Out of scope:** `src/AgentOSBridge.sol` and its tests. They are new, uncommitted work and will be audited separately. Nothing in this report covers them.
- **Compiler:** Solidity `0.8.28`, EVM `cancun`, optimizer 10,000 runs, `bytecode_hash = "none"`. OpenZeppelin Contracts `v5.4.0`.

## What this review adds

The 2026-11-18 reports ([GPT-6.2 Sol](audit-by-gpt-6.2-sol-2026-11-18.md), [Gemini 4 Carbon](audit-by-gemini-4-carbon-2026-11-18.md)) reviewed the contracts with two sources registered, `0x` and `wrap`. Three more were registered on all three chains after those reports:

| Source id | `callTo` | `approveTo` | Selector |
|---|---|---|---|
| `uniswap` | Uniswap SwapProxy | SwapProxy | `execute(address,address,uint256,bytes,bytes[],uint256)` |
| `uniswap-native` | Universal Router (per chain) | none | `execute(bytes,bytes[],uint256)` |
| `okx` | OKX DexRouter (per chain) | OKX TokenApprove (per chain) | `dagSwapTo(...)` |

This review does three things. It re-checks the core invariants against all five sources. It confirms that the deployed bytecode and configuration on each chain match what was reviewed. And it records which earlier findings are still open.

## Executive summary

| Question | Answer |
|---|---|
| **Is it secure?** | **No critical or high-severity issue found.** The approval-isolation design holds for all five registered sources. The Router only ever calls `transferFrom(msg.sender, …)`. The Executor holds no standing approvals. Each allowance it grants is exactly `amountIn` of the sell token, to that source's `approveTo`, and is cleared before `execute` returns. Balance snapshots (`inFloor`, `outBefore`) keep stray Executor balances out of a swap's payout. The fork tests for each new source include a hostile payload: one that tries to reach a bystander's approval, and one that tries to pull a stray Executor balance. Both revert. |
| **Can funds be lost or stolen?** | **Third parties cannot take funds without the user's signature.** No path was found to spend another user's standing Router approval, or a stray Executor balance, through any registered source. Even a compromised owner key cannot pull from approvals or raise the fee above 1%. A user **can** lose value on a swap they sign, if the calldata they sign was built badly or maliciously and their `minAmountOut` is loose. Every one of the five sources lets the caller choose where the input goes. **M-01** covers this. Tokens sent to the Router or WrapAdapter by mistake cannot be recovered. Tokens stranded on the Executor can be recovered only by the owner. |
| **Can swaps revert?** | **Yes**, under the conditions already listed in the earlier reports (expiry, pause, slippage, value mismatch, fee-on-transfer/rebasing input, native receivers that reject ETH, `setFee` while a swap is in flight). This review adds conditions specific to the new sources, listed in [Revert conditions](#revert-conditions-added-by-the-new-sources). |

## Evidence

### Tests

The offline suite was run as follows (Foundry 1.5.1):

```sh
FORK_RPC_8453= FORK_RPC_4663= FORK_RPC_42161= \
  forge test --offline --no-match-path 'test/fork/*' --summary
```

For the contracts in scope, all **84 tests pass, 0 fail**: `RouterSwapTest` 34, `AdminTest` 43, and `InvariantsTest` 7 (128 runs × 64 calls). The suite also ran the out-of-scope `BridgeTest`, which is not counted here.

Coverage (`forge coverage`, offline):

| File | Lines | Statements | Branches | Functions |
|---|---|---|---|---|
| `AgentOSExecutor.sol` | 100% (76/76) | 96.7% | 84.0% (21/25) | 100% |
| `AgentOSRouter.sol` | 100% (59/59) | 98.7% | 93.8% (15/16) | 100% |
| `AgentOSWrapAdapter.sol` | 100% (12/12) | 81.8% | **0% (0/2)** | 100% |

The 0x, Uniswap and OKX fork suites need aggregator API keys and were **not** re-run for this review. Conclusions about live source behaviour come from reading their code and assertions, especially the hostile-payload and replay tests in [`UniswapFork.t.sol`](../test/fork/UniswapFork.t.sol) and [`OkxFork.t.sol`](../test/fork/OkxFork.t.sol).

### On-chain verification (read-only, public RPCs, 2026-11-22)

| Check | Base | Robinhood | Arbitrum |
|---|---|---|---|
| Router at `0x4Cf9…530c` equals the CREATE2 address of the **locally built** initcode with salt `keccak256("agentos.aggregator.v1")` and args `(0x335d…82d8, 0xdB79…282c, 20)`. Because metadata hashing is off, this proves the deployed Router bytecode is the reviewed source. | ✅ | ✅ | ✅ |
| Executor at `0x5118…2FA6` equals `CREATE(router, nonce 1)` | ✅ | ✅ | ✅ |
| `owner()` is Safe `0xA14c…334D`, and `pendingOwner()` is zero | ✅ | ✅ | ✅ |
| Safe is 2-of-3, with no modules and no guard | ✅ | ✅ | ✅ |
| `feeBps` = 20, `feeRecipient` = `0xdB79…282c`, `paused` = false | ✅ | ✅ | ✅ |
| `guardian()` | **unset** | **unset** | **unset** |
| All five sources are `Active`, and `callTo`/`approveTo` match the README and the Safe batches | ✅ | ✅ | ✅ |
| Selectors that are expected to be allowed are allowed | ✅ | ✅ | ✅ |
| `okx`: `dagSwapByOrderId` (`0xf2c42696`) and `uniswapV3SwapTo` (`0x0d5f0e3b`) are refused | ✅ | ✅ | ✅ |
| Router and Executor native balances are 0 | ✅ | ✅ | ✅ |

## Findings

| ID | Severity | Title | Status |
|---|---|---|---|
| M-01 | Medium (integration) | Every registered source lets the caller choose where the input goes, so `minAmountOut` is the only on-chain value guarantee | Open, off-chain control |
| L-01 | Low (operational) | No guardian is set on any chain, so the fast-stop path depends on a 2-of-3 Safe | Open |
| L-02 | Low (operational) | The fee recipient is an EOA that is also one of the three Safe signers | Open |
| I-01 | Info | The WrapAdapter is bound to upgradeable WETH contracts on Arbitrum One and Robinhood Chain | Informational |
| I-02 | Info | The refund guarantee covers only value returned to the Executor | Informational |
| I-03 | Info | A source is gated by selector only, not by input kind | Informational |
| I-04 | Info | The WrapAdapter's revert branches are untested | Open |
| I-05 | Info | Status of earlier findings | See table |

### M-01 — Every registered source lets the caller choose where the input goes

**Evidence:** [Router L103–131](../src/AgentOSRouter.sol#L103-L131); [Executor L185–202](../src/AgentOSExecutor.sol#L185-L202), [L236–242](../src/AgentOSExecutor.sol#L236-L242).

The Executor checks a source id and a 4-byte selector. It checks nothing inside the calldata. For each of the five sources, the calldata itself chooses where the input goes:

| Source | Caller-controlled destination of the input | Where it is shown |
|---|---|---|
| `0x` | `AllowanceHolder.exec(…, target, data)`: `target` is any contract | Gemini LOW-03 |
| `uniswap` | `SwapProxy.execute(router, …)`: the proxy transfers the input to **any** `router` the caller names, then calls it | `test_hostileProxyRouterReachesOnlyTheCallersFundsAndReverts` |
| `uniswap-native` | Universal Router commands: recipients and pool paths are all calldata | — |
| `okx` | `dagSwapTo` paths: `mixAdapters[]` and `assetTo[]` are any addresses. Integrator features such as commission are also set by the route | `test_hostileRouteReachesOnlyTheCallersFundsAndReverts` |
| `wrap` | none (the adapter pays only its caller) | — |

None of these paths can reach someone else's funds. The source pulls through an allowance of exactly the swap's net input, from the Executor, and only during that swap. The fork tests above confirm that a bystander's approval and a stray Executor balance are both out of reach.

The paths can, however, spend the **caller's own** input in a way that leaves the caller with exactly `minAmountOut`. Suppose the calldata comes from a compromised quote service, a man-in-the-middle, a buggy gateway, or a prompt-injected AI agent. That calldata can send the input to an attacker-controlled hop. The hop fills the trade, keeps everything above `minAmountOut`, and passes the Router's check. The `Swapped` event will still carry the trusted `sourceId`.

**Why Medium:** The loss is bounded by the user's own slippage tolerance, and it requires the calldata pipeline to be compromised. But that pipeline now covers four different calldata formats, and an AI agent that signs automatically is the expected user. The earlier reports described this risk for `0x` only. It now applies to every source but `wrap`.

**Recommendation:**

1. **Gateway decoding.** Before wrapping a quote, the gateway should decode the calldata and pin the fields that choose the destination:
   - `0x`: `exec.target` must be in a per-chain allowlist of Settler deployments.
   - `uniswap`: the SwapProxy `router` must equal that chain's Universal Router.
   - `okx`: `receiver` must be the Executor (the README says the gateway already checks this), and the route must carry no commission or referrer data.
   - All sources: `tx.to` must equal the registered `callTo`.
2. **Simulation.** Simulate the exact transaction from the real caller, and reject it if the simulated output falls short of the quote by more than the slippage policy allows. Derive `minAmountOut` from the quote's expected output, not from a free-form agent input.
3. **On-chain option.** For a future version, consider adding source-specific calldata checks in the Executor, such as decoding and pinning the SwapProxy `router` or the 0x `target`. That would move this control on-chain and reduce what the gateway is trusted to do.
4. **Events.** Do not treat `Swapped.sourceId` as authenticated volume.

### L-01 — No guardian is set on any chain

**Evidence:** `Router.guardian()` returns `address(0)` on Base, Robinhood Chain and Arbitrum One. See [Router L197–211](../src/AgentOSRouter.sol#L197-L211) and [Executor L125–133](../src/AgentOSExecutor.sol#L125-L133).

The contracts were designed so that a separate hot key can `pause()` swaps or `disableSource(id)` in seconds, while only the owner can undo either. With no guardian, the only way to stop trading is a 2-of-3 Safe transaction, on each of three chains.

This matters more now than at launch. The system depends on four external routing stacks. OKX has announced an upgrade of its EVM routers. And a compromised aggregator API or gateway would hurt users through M-01, not through the contracts, so stopping swaps quickly is the only on-chain response.

**Recommendation:** Set a guardian on every chain. It can be a dedicated hardware key or a monitoring bot whose key can do nothing else. Write a per-chain runbook for using it. The role cannot unpause, re-enable or move funds, so the cost of this key being compromised is limited to downtime.

### L-02 — The fee recipient is an EOA that is also one of the Safe signers

**Evidence:** `feeRecipient` `0xdB79…282c` has no code on any of the three chains, and appears in `getOwners()` of the Safe `0xA14c…334D` on all three.

1. **Key concentration.** This key receives revenue from every swap, and it is also one of the two signatures needed for any admin change. Its exposure, through use and possible automation, is therefore higher than a cold signer's. If it is lost, the Safe has no remaining spare signer.
2. **Native fee path.** The fee for a native sell is sent with a plain `call`. If this EOA later sets an EIP-7702 delegation whose code rejects native coin or uses too much gas, every native sell with a non-zero fee reverts on every chain at once. Removing the delegation, or calling `setFeeRecipient`, would fix it.

**Recommendation:** Use a dedicated fee-collection address, ideally a separate Safe, that is not an owner signer. If it remains an EOA, do not give it a 7702 delegation.

### I-01 — The WrapAdapter is bound to upgradeable WETH contracts

**Evidence:** [WrapAdapter L30–57](../src/AgentOSWrapAdapter.sol#L30-L57); [Deploy L136–141](../script/Deploy.s.sol#L136-L141).

The Arbitrum One WETH (`0x82aF…Bab1`, implementation `0x8b19…a668`) and the Robinhood Chain WETH (`0x0Bd7…AD73`, implementation `0xc6b8…947e`) are EIP-1967 proxies. Base's WETH is the non-upgradeable predeploy.

The adapter is immutable and assumes three things about WETH: that `withdraw` sends native coin **from the WETH address** (its `receive` checks `msg.sender == weth`), that `transferFrom` respects allowance, and that `deposit` mints 1:1. An upgrade that changes any of these would break the `wrap` source or change what it can reach. This is a trust assumption on the chain operators, not a defect.

**Recommendation:** Monitor the implementation slot of these WETH contracts. If it changes, disable `wrap` until the new implementation has been reviewed.

### I-02 — The refund guarantee covers only value returned to the Executor

**Evidence:** [Executor L201–213](../src/AgentOSExecutor.sol#L201-L213).

The Executor refunds `inAfter − inFloor` and forwards `outAfter − outBefore`. Value the route leaves anywhere else is lost to the user. Examples:

- Native coin left inside the Universal Router because the command list wraps less than `msg.value` and does not end with a `SWEEP`. Anyone can sweep it from there.
- Dust of an intermediate token sent back to the Executor. This becomes a stray balance that only the owner can rescue.

Exact-in quotes for the gateway's flow consume the full input, so this is informational. It does mean the `refunded` value in `Swapped` should not be read as "everything unspent".

**Recommendation:** Only wrap exact-in quotes. For `uniswap-native`, reject command lists that do not consume all of `msg.value`.

### I-03 — A source is gated by selector only, not by input kind

**Evidence:** [Executor L236–260](../src/AgentOSExecutor.sol#L236-L260).

`uniswap-native` (`approveTo = 0`) also accepts ERC-20 sells, and `uniswap`/`okx` accept native sells. The wrong combination is harmless: either no allowance is granted, or the source receives value it cannot use. The Router then reverts with `InsufficientOutput` or the source's own error. It costs the caller only gas. The gateway should still map each source id to the input kind it supports, so that it never produces such a transaction.

### I-04 — The WrapAdapter's revert branches are untested

Branch coverage of [`AgentOSWrapAdapter.sol`](../src/AgentOSWrapAdapter.sol) is 0/2. Neither the `OnlyWeth` revert in `receive()` nor the `NativeTransferFailed` revert in `withdraw` is exercised. These are one-line checks and both look correct, but `OnlyWeth` is the reason the adapter can safely accept native coin. A unit test should cover both.

### I-05 — Status of earlier findings

| Earlier finding | Status at `6b332f9` |
|---|---|
| Gemini LOW-01 (`approveTo` validation), LOW-02 (guardian could remove ids for good) | Resolved, re-confirmed ([Executor L106–152](../src/AgentOSExecutor.sol#L106-L152)) |
| Gemini LOW-03 / GPT M-02 (caller-controlled routes; settlement checks only recipient, asset and minimum) | Open. Now covers four sources (**M-01**) |
| Gemini LOW-04 / GPT L-02 (fee charged on gross input; fee changes invalidate quotes in flight) | Open, by design. The Router does not bind the expected fee to the quote |
| Gemini LOW-05 / GPT L-03 (rebasing input, native receivers, token quirks) | Open (gateway token filter) |
| GPT L-01 (no recovery on Router or WrapAdapter) | Open, by design |
| Gemini INFO-04 (unconditional `forceApprove(approveTo, 0)`) | Open ([Executor L197–199](../src/AgentOSExecutor.sol#L197-L199)). It costs one extra approval per swap and fails tokens that revert on `approve(0)`, even when the allowance is already 0 |
| Gemini INFO-06 (no WETH code check in the WrapAdapter constructor) | Open, mitigated by the deploy script |

## Invariants re-checked against the new sources

| Invariant | `uniswap` | `uniswap-native` | `okx` |
|---|---|---|---|
| A source can pull at most `amountIn` of `tokenIn` from the Executor | ✅ SwapProxy `transferFrom`, allowance = net | ✅ no allowance; Permit2 is never approved and the Executor cannot sign (no EIP-1271) | ✅ TokenApprove `transferFrom`, allowance = net |
| No allowance survives the transaction | ✅ | n/a | ✅ cleared even if OKX's approval contracts are later changed by their admin |
| A replay outside the Router pays the Executor, not the caller (no fee bypass) | ✅ recipient is written into the calldata | ✅ | ✅ `dagSwapTo` only; `dagSwapByOrderId` refused on-chain |
| A stray Executor balance cannot be paid out | ✅ snapshot plus allowance bound | ✅ | ✅ |
| Re-entering the Router or Executor from a hop | blocked (`ReentrancyGuardTransient` on `swap`, `execute`, `rescue`) | blocked | blocked |

## Revert conditions added by the new sources

| Condition | Result |
|---|---|
| The OKX API answers with an entry point other than `dagSwapTo` (e.g. `uniswapV3SwapTo` on single-pool Arbitrum routes, or `dagSwapByOrderId` when no receiver is given) | `SelectorNotAllowed(selector)`. The gateway must use another source |
| OKX replaces its DexRouter (announced). The `okx` id stays bound to the old address | Swaps keep working until OKX retires the old router, then revert inside it. A new router needs a new source id |
| An ERC-20 sell sent to `uniswap-native`, or a native sell sent to `uniswap`/`okx` | Source revert or `InsufficientOutput` (I-03) |
| The SwapProxy `router`, 0x `target` or OKX adapter is not a real venue | `InsufficientOutput(0, min)`. The whole transaction rolls back (M-01 when output stays above the minimum) |
| A Universal Router / OKX route that relies on Permit2 for the input | Reverts. The Executor never approves Permit2 |
| `feeRecipient` EOA gains a 7702 delegation that rejects native coin | `NativeTransferFailed()` on every native sell with a non-zero fee (L-02) |

## Release gates

1. **Now:** Set a guardian on all three chains (L-01). Make sure the gateway decodes and pins the destination fields per source, and simulates before handing out calldata (M-01).
2. **Ongoing:** Monitor `SourceAdded`/`SourceDisabled`/`SourceRemoved`, unexpected Executor balances, WETH implementation slots on Arbitrum and Robinhood (I-01), and OKX router replacement.
3. **Next version of the contracts:** Consider on-chain pinning of per-source destination fields (M-01), binding the expected fee to the quote, and the conditional allowance reset (INFO-04).

**Bottom line:** At `6b332f9`, the Router, Executor and WrapAdapter are deployed exactly as reviewed and configured as documented. They keep users' standing approvals and stray balances safe across all five registered sources. The remaining risk is off-chain: the calldata a user signs, and how quickly swaps can be stopped. Both can be fixed without redeploying.
