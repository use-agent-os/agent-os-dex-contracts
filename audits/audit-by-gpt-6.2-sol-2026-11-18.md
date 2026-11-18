# AgentOS DEX Contracts — Security Audit

**Date:** 2026-11-18 · **Reviewer:** GPT-6.2 Sol  
**Revision:** `56926a6d491f4b7fcdfab8b1f663261486fa680c`  
**Recommendation:** Consider a controlled gateway rollout for supported tokens once the deployment and chain integrations are verified. This recommendation assumes the configured aggregator supplies correct calldata and the targets it calls are trusted. It is not a sign-off for arbitrary calldata submitted directly to the Router.

## Audit trust model and assumptions

**A-01 — Trusted aggregator and downstream targets.** This report assumes the configured aggregator provides correct calldata for the intended trade and trusts the contracts that calldata calls, including downstream targets. Malicious or compromised behavior by those trusted dependencies is outside this assessment. Trusting the aggregator does not guarantee fair pricing, fill availability, or that the gateway supplies the user's intended swap parameters.

**What the contracts enforce:** [`Router.swap`](../src/AgentOSRouter.sol#L99-L118) is public and accepts caller-supplied calldata. The [Executor registry and selector checks](../src/AgentOSExecutor.sol#L98-L113) ([dispatch check](../src/AgentOSExecutor.sol#L205-L211)) limit the top-level entry point, not calldata provenance or nested calls. The trusted-calldata conclusions therefore apply to swaps using the aggregator-issued calldata unchanged through the intended integration. Direct calls can use other calldata even today, and gateway filtering does not constrain them on-chain. This revision does not establish safety for arbitrary caller-supplied routes. If the product requires this trust model to hold for all public calls, enforce calldata provenance or source-specific constraints on-chain and reassess that path.

The following remain in scope despite the trusted-aggregator assumption:

- Whether the Router can pull unrelated users' ERC-20 funds or leave standing approvals exposed.
- Whether the Executor's temporary approval and balance accounting protect ordinary standard-token swaps.
- Whether the Router enforces the caller-supplied recipient and minimum output atomically.
- Revert conditions, native transfer behavior, unsupported token behavior, fee semantics, accidental transfers, and deployment/operations.
- Integration mistakes where the gateway fails to preserve the user's intended parameters, even if the aggregator itself is trusted.

## Executive summary

| Question | Answer |
| --- | --- |
| Is security guaranteed? | **No absolute guarantee.** No confirmed critical or high-severity issue was identified in the reviewed source under the stated trusted-aggregator model. The Router restricts ERC-20 pulls to the immediate caller; with standard tokens, the Executor grants a bounded allowance and clears it, and the Router enforces a positive minimum output. The design relies on the trusted aggregator and its downstream targets, and it does not guarantee token correctness, fair pricing, or successful execution for arbitrary assets. |
| Can funds be lost or stolen? | **Yes, under specific conditions.** A successful but misdirected or incorrectly parameterized trade can lose value, even when the aggregator is trusted, if user intent is not preserved or the token is unsupported. Assets sent to the Router or WrapAdapter by mistake have no built-in recovery path. If the trusted-aggregator assumption fails, the contract does not independently protect arbitrary downstream execution or pre-existing Executor balances. No public path to drain an unrelated account's standing Router allowance was identified with standard ERC-20 behavior. |
| Can swaps revert? | **Yes.** Expected causes include expiry, pause, insufficient output, bad native value, insufficient balance or allowance, invalid or removed routes, incompatible tokens, and native recipients that reject payments or refunds. A top-level transaction revert rolls back in-transaction transfers, fees, and approval changes; the sender still pays gas, and approvals from earlier transactions are not undone. |

## Scope and evidence

- In scope: [`AgentOSRouter.sol`](../src/AgentOSRouter.sol), [`AgentOSExecutor.sol`](../src/AgentOSExecutor.sol), and [`AgentOSWrapAdapter.sol`](../src/AgentOSWrapAdapter.sol). The deployment script, README, pinned OpenZeppelin code, and existing tests were read for integration context. The aggregator and its downstream targets are treated as trusted dependencies under the trust model above.
- The proposed configuration registers 0x AllowanceHolder and a WETH adapter on Base (8453) and Robinhood Chain (4663). The deployed bytecode, per-chain addresses and roles, actual 0x/WETH dependencies, liquidity routes, gateway, wallet UI, and quote service were not independently verified. This is a source review, not a sign-off on a deployment.
- In the original audit run, offline compilation with **Solidity 0.8.28** and **Foundry 1.5.1** succeeded. **77 local tests passed, 0 failed:** 70 unit/fuzz tests (including a 512-run fee fuzz test) and 7 invariants (128 runs × 64 calls each). The 14 live fork tests were excluded. This report revision changes the trust model, not contract code or test evidence.
- Existing tests cover input isolation, allowance cleanup, stray balances with the mock source, wrap/unwrap, slippage, and atomic rollback. Invariants exercise standard mocks, not arbitrary targets/tokens; the handler is configured with `fail_on_revert = false`. Its occasional reverts do not fail the invariant campaign and should not be interpreted as evidence that production swaps cannot revert.

Offline verification command:

```sh
FOUNDRY_PROFILE=default FORK_RPC_8453= FORK_RPC_4663= \
  forge test --offline --no-match-path 'test/fork/*' --summary
```

## Findings

| ID | Severity | Finding | What is at risk |
| --- | --- | --- | --- |
| M-02 | Medium — integration | Settlement guarantees only the caller's supplied recipient, asset, and minimum | Value of the active swap if the gateway or user-signing pipeline does not preserve intent |
| L-01 | Low | Some accidental balances have no recovery path | Full amount accidentally sent; not a drain of normal swaps |
| L-02 | Low | Fees are charged on gross input, even when most input is refunded | Quoting consistency and effective fee on partial fills |
| L-03 | Low | Native sends and token behavior can make valid-looking swaps unfillable | Availability and gas; a reverted swap does not consume principal |

### M-02 — Settlement guarantees only the supplied recipient, asset, and minimum

**Evidence:** [Router L27–40](../src/AgentOSRouter.sol#L27-L40), [L99–130](../src/AgentOSRouter.sol#L99-L130), [L169–180](../src/AgentOSRouter.sol#L169-L180), [L237–239](../src/AgentOSRouter.sol#L237-L239); [Executor L159–188](../src/AgentOSExecutor.sol#L159-L188).

The Router tests whether the supplied recipient's reported balance of the supplied output asset increased by at least `minAmountOut`. It does not authenticate `quoteId`, enforce payout provenance, or check a market price. The output token supplies its own `balanceOf` and can report misleading balances; rebasing or callback-driven balance changes can also make a delta differ from the amount transferred by the route. On input, the Router checks the Executor's credit, not the caller's debit; an unsupported token that charges a separate sender-side surcharge can debit more than the nominal `amountIn` without failing that check. A successful transaction can be economically bad if the gateway or user-signing pipeline supplies the wrong recipient, minimum, token, or amount. Trusting the aggregator does not replace preserving the user's intended parameters, and MEV or adverse execution within the signed limit is not prevented by this contract.

**Impact and prerequisite:** A user can lose some or nearly all of the value of the signed trade if the token is unsafe or the gateway/signing flow fails to preserve user intent. This is an integration boundary, not a demonstrated bypass of a correctly signed minimum for normal assets. Swaps with no qualifying balance increase revert.

The Executor also does not recheck its balances after an outgoing refund or payout for the asset being sent. A nonstandard token that charges the sender an extra debit can reduce a pre-existing Executor balance even when the route itself is trusted.

**Recommendation:** Maintain a vetted token list by chain and address. Bind chain ID, Router address, source, token pair, gross input, recipient, minimum output, deadline, and quote calldata to the user's confirmed intent; validate at the gateway and independently display the important fields in the wallet/UI. Reject inconsistent or stale quotes, enforce realistic slippage policy, and simulate the exact transaction before signing or submission. Treat `quoteId` as an analytics reference, not authorization, and do not treat `Swapped` alone as proof of real volume.

### L-01 — Some accidental balances have no recovery path

**Evidence:** [Router L149–183](../src/AgentOSRouter.sol#L149-L183), [Executor L91–92](../src/AgentOSExecutor.sol#L91-L92), [L190–199](../src/AgentOSExecutor.sol#L190-L199), [WrapAdapter L35–57](../src/AgentOSWrapAdapter.sol#L35-L57).

The Router rejects ordinary native transfers and lacks a recovery method, but ERC-20 transfers and forced native transfers can still credit it. The WrapAdapter similarly has no general recovery method and restricts ordinary native receipts to WETH. Payouts/refunds sent to the Executor outside the swap, or in an asset outside the declared pair, can remain there; only the owner can rescue them and there is no user claim ledger. An input token that over-credits the Executor is accepted by the Router's `>= netAmount` check, but the Executor includes that excess in its protected starting balance rather than returning it as a refund.

**Recommendation:** Never present these contracts as deposit addresses. Restrict routes to verified payout/refund assets and channels, monitor unexpected balances, and publish an Executor recovery policy. Reject unsupported over-crediting or nonstandard input tokens. If recovery is required for the Router or WrapAdapter, design it explicitly before deployment; the contracts are not upgradeable.

### L-02 — Gross-input fees can be high relative to the fill

**Evidence:** [Router L119–122](../src/AgentOSRouter.sol#L119-L122), [L151–182](../src/AgentOSRouter.sol#L151-L182), [L189–195](../src/AgentOSRouter.sol#L189-L195); [Executor L182–187](../src/AgentOSExecutor.sol#L182-L187).

The Router calculates `floor(amountIn × feeBps / 10,000)` and charges it before execution. The Executor refunds unused net input, not the fee. The 1% cap applies to gross input, not the amount actually traded. A 1-unit fee on a 100-unit gross order is within the cap even if only 1 unit of net input is filled and the remaining 98 units are refunded. The owner can change the fee between quote and inclusion, which can also invalidate source calldata calculated for a different net input. This is a fee-policy and quote-consistency issue, not a fee-cap bypass.

**Recommendation:** Disclose fee-on-gross and partial-fill economics. Requote when fees change; for a future revision, bind the expected or maximum fee and consider a finalized fee on actual consumption if consistent with the product policy and supported by the source.

### L-03 — Native sends and token behavior can make valid-looking swaps unfillable

**Evidence:** [Router L119–128](../src/AgentOSRouter.sol#L119-L128), [L157–179](../src/AgentOSRouter.sol#L157-L179); [Executor L171–187](../src/AgentOSExecutor.sol#L171-L187), [L235–240](../src/AgentOSExecutor.sol#L235-L240); [WrapAdapter L39–56](../src/AgentOSWrapAdapter.sol#L39-L56).

Native fees, output, and input refunds use synchronous transfers. A fee recipient that rejects native coin blocks native-input swaps that owe a non-zero fee. The Executor refunds the immediate Router caller, not necessarily the end user: a smart wallet or integration contract that rejects native coin can therefore cause a partial fill with a native remainder to revert. A recipient that immediately forwards native output may receive the transfer successfully but fail the Router's final balance check. Token pauses, blacklists, transfer taxes, rebases, and nonstandard approvals can also break collection, payout, refund, or cleanup. A conventional output transfer tax can work only if the measured recipient delta still passes the minimum. `Swapped.refunded` is the nominal amount sent by the Executor, not a verified balance increase for the caller, and it excludes any refund paid directly by the source.

**Recommendation:** Verify native receipt behavior for the fee recipient and supported smart accounts, including partial fills. Restrict token support to tested behaviors and expose clear preflight errors. If broad receiver support is a product requirement, consider separate, explicitly selected destinations or claimable payouts and re-audit those custody changes.

## Revert conditions

| Area | Condition and likely result |
| --- | --- |
| Router entry | `EnforcedPause()` while paused; `ReentrancyGuardReentrantCall()` on reentrant entry. On a chain without EIP-1153/Cancun support, transient-storage opcodes can fail rather than report a custom error. |
| Swap parameters | `Expired()` when `block.timestamp > deadline` (equality is valid); `ZeroAmount()`; `ZeroMinAmountOut()`; `SameToken()`; `InvalidRecipient()` for zero, Router, or Executor; `InvalidValue()` for mismatched native value or non-zero value with ERC-20 input. |
| Balance and transfer checks | Invalid token addresses or bad `balanceOf` responses can revert; insufficient input balance or Router allowance, token restrictions, and failed `transferFrom`/`transfer` may bubble token errors or cause `SafeERC20FailedOperation`. A transfer that credits the Executor less than net usually raises Router `InsufficientInput()`; a net balance decrease triggers arithmetic underflow first. Executor has a separate insufficient-input backstop. |
| Source dispatch | `SourceNotActive()` for unknown or removed sources; `SelectorNotAllowed()` for missing/disallowed selectors; `NotRouter()` for direct `execute` calls; `InvalidValue()` if the Executor's value check fails. Aggregator errors are propagated and may include stale quotes, insufficient liquidity, mismatched route amounts, rejected targets or calldata, or gas exhaustion. |
| Settlement and cleanup | `InsufficientOutput()` when the final recipient delta is non-negative but below the minimum; `InputOverspent()` if measured input drops below its floor. Approval setup/reset or token payout/refund may revert. Native fee, output, or refund rejection may cause `NativeTransferFailed()`; native receipt restrictions on directly calling the adapter may cause `OnlyWeth()`. |
| Arithmetic and ABI | Solidity panic `0x11` can occur if a balance delta is negative (Executor output, Router recipient output or Executor input credit), or if a non-zero fee multiplied by an extreme `amountIn` overflows. Malformed ABI data and execution/memory exhaustion need not return a readable reason. |
| Administration and deployment | Wrong roles, an invalid initial owner, excessive fees, invalid fee/rescue recipients or source definitions, reused or inactive IDs, repeated pause/unpause in the wrong state, or renunciation all fail. A CREATE2 collision, unsupported chain ID in the deployment script, or missing WETH/AllowanceHolder code can also prevent deployment or setup. |

For triage, first confirm the failed call was the swap itself, then decode the revert at the deepest failing frame. Check role/source status, Router allowance, token addresses, native value, fee configuration, and quote freshness before retrying. For a native-input route, the source receives the gross amount minus the AgentOS fee; for an ERC-20 route, it receives zero native value. Compare that with the aggregator's quoted transaction value and reject incompatible quotes, including routes that require a separate native payment. For aggregator errors or repeated failures, simulate again from the actual caller with the same calldata and `msg.value`; do not simply lower the user's minimum to force execution.

## Production release gates

1. **Before enabling trading:** Verify that the deployed source registry, approval target, calldata forwarding, WETH configuration, and chain support match the reviewed integration. Confirm the Safe has accepted ownership, the guardian and fee recipient are correct, and the gateway and signer preserve aggregator-issued calldata and apply the quote and token controls in M-02.
2. **Before lifting limits:** Run the existing Base and Robinhood Chain fork suites and verify representative routes with production settings. Extend validation to cover smart-wallet refunds, fee changes during quote validity, actual token compatibility, and dependency drift. A green retry-based fork suite does not guarantee that every quoted route is fillable.
3. **During rollout:** Limit the initial gateway rollout to vetted tokens and trusted sources. Monitor failed swaps, fee changes, unexpected Executor balances, and dependency changes that could invalidate A-01. Keep a multisig and guardian runbook ready for pausing, source removal, and recovery.

**Bottom line:** With intact calldata from the trusted aggregator, trusted downstream targets, and supported tokens, no critical or high-severity issue was confirmed in the reviewed source. Normal swaps can still revert, and successful trades with incorrect user parameters can still lose value. A controlled rollout remains conditional on per-chain integration verification.
