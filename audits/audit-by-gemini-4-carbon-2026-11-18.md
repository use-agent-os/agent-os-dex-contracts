# Smart Contract Security Audit Report — AgentOS DEX Contracts

- **Auditor:** Gemini 4 Carbon
- **Date:** November 18, 2026
- **Repository:** `agent-os-dex-contracts`
- **Initial Commit Reviewed:** `56926a6d491f4b7fcdfab8b1f663261486fa680c`
- **Fix Verification Commit:** `9c7ce15e7318172258c88ca9a3853fbeee8ee148`
- **Target Scope:** `src/AgentOSRouter.sol`, `src/AgentOSExecutor.sol`, `src/AgentOSWrapAdapter.sol` (plus deployment context in `script/Deploy.s.sol` and `foundry.toml`)
- **Compiler & EVM Target:** Solidity `0.8.28`, EVM `cancun` (`optimizer = true`, `optimizer_runs = 10000`)
- **Dependencies:** OpenZeppelin Contracts `v5.4.0`

---

## Executive Summary

The AgentOS DEX smart contract suite (`572` total lines across three immutable contracts at `9c7ce15`) implements an on-chain fee-taking router and aggregator execution layer. Users approve and call `AgentOSRouter`, which deducts an upfront protocol fee (hard-capped at `1%` / `100 bps`) and delegates swap execution to an isolated `AgentOSExecutor` contract.

Overall, **the codebase demonstrates high engineering quality, strong security invariants, and minimalist design**. No Critical or High severity vulnerabilities capable of draining user approvals or stealing protocol/user funds were identified. Following the initial review, commit `9c7ce15` cleanly resolved **[LOW-01]**, **[LOW-02]**, and the deployment idempotency portion of **[INFO-06]**, adding 7 new unit tests (`84` offline unit/fuzz/invariant suites passing).

### Direct Answers to Key Audit Questions

#### 1. Is the contract architecture secure? (`Có đảm bảo security không?`)
**Yes — the core security architecture is strong and production-grade**, provided the off-chain gateway and operational procedures follow the documented source-registration rules:
- **Strict Approval Isolation:** Users only ever approve `AgentOSRouter`. `AgentOSRouter` never executes arbitrary external calldata, has no `delegatecall`, and only invokes `safeTransferFrom(msg.sender, ...)` on user-specified tokens. All untrusted aggregator calldata runs inside `AgentOSExecutor`, which holds **zero** standing user approvals and resets all per-swap ERC-20 allowances back to `0` before returning.
- **No Upgradeability Risk:** All three contracts are immutable (no proxies), ownership uses `Ownable2Step` with `renounceOwnership()` disabled, fees are bounded by an immutable constant `MAX_FEE_BPS = 100` (1%), and transient-storage reentrancy locks (`ReentrancyGuardTransient`) protect all state-changing swap and rescue entry points.
- **Hardened Source Registry & Guardian Separation (Verified at `9c7ce15`):** Both `callTo` and non-zero `approveTo` targets are validated on registration (`_isUsableTarget`). A compromised `guardian` hot key can pause swaps or temporarily `disableSource(id)`, which `owner` can safely undo via `enableSource(id)` without altering the source's immutable `(callTo, approveTo, selectors)` binding; permanent `removeSource(id)` is restricted strictly to `owner`.
- **Actual Balance-Delta Verification:** Output slippage (`minAmountOut`) is verified directly against the recipient's actual post-swap balance delta (`_balanceOf(tokenOut, recipient) - recipientBefore`), rather than trusting return values from `AgentOSExecutor` or external DEX aggregators.

#### 2. Can funds be lost or hacked? (`Có khả năng bị mất tiền hay bị hack không?`)
**No external attacker can drain user wallets, standing ERC-20 approvals, or stray funds held by `AgentOSExecutor`**, even under hostile calldata or a compromised admin key:
- **Standing Approvals Are Safe Even If `owner` Is Compromised:** Even in a worst-case scenario where the `owner` key is compromised, the attacker **cannot** pull tokens from users who granted `type(uint256).max` approvals to `AgentOSRouter`, **cannot** raise fees above `1%`, and **cannot** overwrite existing source IDs (`"0x"`, `"wrap"`).
- **Stray Balances on `AgentOSExecutor` Cannot Be Swept:** `AgentOSExecutor` tracks `inFloor` and `outBefore` balance snapshots and wraps `WETH9.withdraw` inside `AgentOSWrapAdapter` (requiring `transferFrom` allowance). Stray tokens or native coins sent to `AgentOSExecutor` cannot be extracted by swappers or MEV bots and can be recovered by `owner` via `rescue()`.
- **Scenarios Where Value Loss *Can* Occur (User / Operational / Off-Chain):**
  1. **Accidental Direct Transfers to `AgentOSRouter`:** Any ERC-20 tokens sent directly to `AgentOSRouter` via `transfer()` (or ETH force-sent via `SELFDESTRUCT` / pre-deployment funding) are **permanently irrecoverable**, as `AgentOSRouter` intentionally omits a `rescue()` function.
  2. **Direct Calldata Replay Outside `AgentOSRouter`:** If a user extracts `0x` calldata from the gateway and submits it directly to `AllowanceHolder` to bypass the fee, their sell tokens are spent and the output lands inside `AgentOSExecutor` (recoverable only with `owner` intervention via `rescue()`).
  3. **Untrusted / Manipulated Off-Chain `callData` with Loose `minAmountOut`:** Because `0x` `AllowanceHolder.exec` forwards calls to an arbitrary caller-specified `target`, if an AI agent or frontend accepts manipulated `callData` (e.g., via prompt injection or a compromised API) with a loose `minAmountOut`, a malicious `target` inside `exec` can skim positive slippage down to `minAmountOut` (see **[LOW-03]**).
  4. **Upfront Fee on Partial Fills:** Protocol fees are charged on the gross `amountIn` and are not refunded proportionally if the aggregator only partially consumes the input (see **[LOW-04]**).
  5. **Future Misconfigured Sources:** If `owner` ever violates the source-registration rules by whitelisting a selector that spends its caller's balance without an allowance (e.g., raw `WETH9.withdraw`, `ERC20.transfer`, or `ERC4626.redeem`), stray balances on `AgentOSExecutor` in tokens *other* than `tokenIn` could be extracted.

#### 3. Under what conditions will transactions revert? (`Có trường hợp nào bị revert không?`)
**Yes — beyond normal slippage and deadline checks, there are several non-obvious token, smart-account, and admin interaction cases that will cause swaps to revert.** Section **4 (Comprehensive Revert Matrix)** catalogs all **24 specific revert scenarios**, most notably:
- **Share-based rebasing tokens (e.g., `stETH`) as `tokenIn`** reverting ~50% of the time with `InsufficientInput()` due to 1–2 wei share-rounding on `transferFrom` (**[LOW-05]**).
- **Fee-on-transfer tokens**: Always revert as `tokenIn` (`InsufficientInput()`), and suffer **double transfer tax** as `tokenOut` (`Source -> Executor -> recipient`), reverting with `InsufficientOutput()` unless off-chain slippage accounts for two hops.
- **Auto-forwarding smart contract `recipient`s** (e.g., CEX deposit sweepers or payment splitters that forward ETH inside `receive()`) reverting with `InsufficientOutput()` or `Panic(0x11)` underflow (**[INFO-01]**).
- **Smart contract callers (`msg.sender`) without a payable `receive()`** reverting with `NativeTransferFailed()` whenever an aggregator refunds even `1 wei` of unspent native coin, even if `p.recipient` is an EOA (**[INFO-02]**).
- **`feeRecipient` blacklisted on USDC/USDT/USDG or rejecting ETH**, causing a global DoS on swaps of that asset until `owner` updates `feeRecipient`.
- **Encoding gross `amountIn` instead of `amountIn - feeAmount`** in `AgentOSWrapAdapter.withdraw(amount)` calldata or setting `minAmountOut > amountIn - feeAmount` on wraps/unwraps.
- **In-flight `setFee()` changes** invalidating pending mempool swaps whose aggregator `callData` hardcoded the prior `netAmount`.

---

## 1. Scope & Test Verification

| File | Lines (`9c7ce15`) | Description |
|---|---:|---|
| `src/AgentOSRouter.sol` | 240 | User-facing entry point; collects upfront fee, transfers net input to Executor, verifies recipient output delta, manages `owner`/`guardian`/`pause`/fee config. |
| `src/AgentOSExecutor.sol` | 274 | Isolated execution sandbox; manages immutable-per-ID aggregator source & selector registry (`Active`/`Disabled`/`Removed`), grants/clears temporary allowances, forwards output and unspent input refunds, provides owner `rescue()`. |
| `src/AgentOSWrapAdapter.sol` | 58 | Stateless WETH9 adapter requiring ERC-20 allowance via `safeTransferFrom` on `withdraw(uint256)`. |

**Automated Test Suite Results (at `9c7ce15`):**
- `77` unit & fuzz tests (`34` in `RouterSwapTest`, `43` in `AdminTest`) — **PASSED**
- `7` stateful invariant campaigns (`InvariantsTest`, `128` runs × `64` calls = `8,192` calls per invariant) — **PASSED**
- `14` live fork tests (`BaseForkTest`, `RobinhoodForkTest`) — Present (skipped offline without RPC)

---

## 2. Summary of Findings

| ID | Severity | Title | Location (`9c7ce15`) | Status |
|---|---|---|---|---|
| **LOW-01** | Low | `addSource` lacks validation on non-zero `approveTo`, risking permanent bricking of a `sourceId` | `AgentOSExecutor.sol:106-119` | **Resolved** (`9c7ce15`) |
| **LOW-02** | Low | Compromised hot-key `guardian` can irreversibly destroy canonical `sourceId`s (`"0x"`, `"wrap"`) | `AgentOSExecutor.sol:125-152` | **Resolved** (`9c7ce15`) |
| **LOW-03** | Low | `AllowanceHolder.exec` permits arbitrary `target` calls, allowing slippage skimming & source-tag spoofing if `callData` is untrusted | `Deploy.s.sol:79`, `AgentOSExecutor.sol:190` | Open (Off-Chain Boundary) |
| **LOW-04** | Low | Upfront fee is charged on gross `amountIn` and not refunded proportionally on partial fills | `AgentOSRouter.sol:119, 155, 171` | Open (By Design) |
| **LOW-05** | Low | Share-based rebasing tokens (e.g., `stETH`) unpredictably revert with `InsufficientInput` due to 1–2 wei rounding | `AgentOSRouter.sol:176-180` | Open (Gateway Token Filter) |
| **INFO-01** | Informational | Auto-forwarding smart contract `recipient` breaks balance-delta measurement (`InsufficientOutput` / `Panic(0x11)`) | `AgentOSRouter.sol:120, 127` | Informational |
| **INFO-02** | Informational | Smart contract `msg.sender` without `receive()` reverts on 1-wei native refunds even when `recipient` is an EOA | `AgentOSRouter.sol:163`, `AgentOSExecutor.sol:212` | Informational |
| **INFO-03** | Informational | Fee floor rounding enables zero-fee micro-swaps on low-decimal tokens across low-gas L2s | `AgentOSRouter.sol:119` | Informational |
| **INFO-04** | Informational | Unconditional `forceApprove(approveTo, 0)` adds unnecessary gas and blocks zero-approve-reverting tokens on full fills | `AgentOSExecutor.sol:197-199` | Informational |
| **INFO-05** | Informational | Cancun EVM opcodes (`TLOAD`, `TSTORE`, `MCOPY`, `PUSH0`) limit deterministic-address expansion to non-Cancun chains | `foundry.toml:14`, `AgentOSRouter.sol:9` | Informational |
| **INFO-06** | Informational | Missing `weth` code check in `AgentOSWrapAdapter` constructor & non-idempotent CREATE2 steps in `Deploy.s.sol` | `AgentOSWrapAdapter.sol:35`, `Deploy.s.sol:62-133` | **Partially Resolved** (`9c7ce15`) |

---

## 3. Detailed Findings & Recommendations

### [LOW-01] `addSource` Lacks Validation on Non-Zero `approveTo`, Risking Permanent Bricking of a `sourceId`

- **Severity:** Low
- **Status:** **Resolved** in commit `9c7ce15`
- **Location:** `src/AgentOSExecutor.sol:106-119, 232-234`

#### Description
In the initial revision (`56926a6`), `AgentOSExecutor.addSource` validated `callTo` (`callTo.code.length != 0 && callTo != router && callTo != address(this)`), because once registered, a `bytes32 id` can never be edited or reused (`SourceExists()`). However, `approveTo` received no validation when `approveTo != address(0)`. For aggregators with separate approval contracts (such as OKX DEX's `TokenApprove`), passing an address without code on the target chain, `router`, or `address(this)` succeeded and permanently burned that `sourceId` on that chain.

#### Fix Verification (`9c7ce15`)
`AgentOSExecutor.addSource` now validates both `callTo` and any non-zero `approveTo` via `_isUsableTarget`:
```solidity
if (id == bytes32(0) || selectors.length == 0 || !_isUsableTarget(callTo)) revert InvalidSource();
if (approveTo != address(0) && !_isUsableTarget(approveTo)) revert InvalidSource();
```
where `_isUsableTarget(target)` checks `target.code.length != 0 && target != router && target != address(this)`. `approveTo == address(0)` remains valid for allowance-free sources, and unit test `test_addSourceRejectsAnUnusableAllowanceTarget` verifies all rejection paths. *(Minor note: `selectors[i] == bytes4(0)` is still permitted if explicitly passed by `owner`, which is harmless in practice.)*

---

### [LOW-02] Compromised Hot-Key `guardian` Can Irreversibly Destroy Canonical `sourceId`s

- **Severity:** Low
- **Status:** **Resolved** in commit `9c7ce15`
- **Location:** `src/AgentOSExecutor.sol:42-47, 125-152`

#### Description
In the initial revision (`56926a6`), `guardian` (intended for an operational hot key) was authorized to call `Executor.removeSource(id)`, permanently setting `_sources[id].status = SourceStatus.Removed`. Because removed IDs can never be re-enabled or reused, a compromised `guardian` hot key or false-positive alert could permanently destroy canonical IDs (`"0x"`, `"wrap"`), forcing off-chain gateway reconfiguration to new IDs.

#### Fix Verification (`9c7ce15`)
Commit `9c7ce15` introduced `SourceStatus.Disabled` with clean role separation:
- `disableSource(id)` (`owner` or `guardian`): Transitions `Active -> Disabled` (`SourceDisabled` event). Swaps and `isSelectorAllowed` treat `Disabled` as inactive (`SourceNotActive()`).
- `enableSource(id)` (`onlyOwner`): Transitions `Disabled -> Active` (`SourceEnabled` event) with the exact original `(callTo, approveTo, selectors)` untouched. Cannot re-enable a `Removed` source (`SourceNotDisabled()`).
- `removeSource(id)` (`onlyOwner`): Permanently transitions `Active` or `Disabled -> Removed` (`SourceRemoved` event), allowing `owner` to permanently retire a source that `guardian` already disabled without briefly re-enabling it first.
- `addSource(id, ...)`: Still requires `status == SourceStatus.None`, preserving the guarantee that an ID's meaning can never be overwritten.

All state transitions and role boundaries were verified against the code and 8 unit tests in `test/unit/Admin.t.sol`.

---

### [LOW-03] `AllowanceHolder.exec` Permits Arbitrary `target` Calls, Allowing Slippage Skimming & Source-Tag Spoofing if `callData` Is Untrusted

- **Severity:** Low
- **Status:** Open (Off-Chain Boundary)
- **Location:** `script/Deploy.s.sol:79`, `src/AgentOSExecutor.sol:190`, `src/AgentOSRouter.sol:127-130`

#### Description
`Deploy.s.sol` registers `"0x"` with `callTo = ALLOWANCE_HOLDER` (`0x0000000000001fF3684f28c67538d4D072C22734`) and selector `IAllowanceHolder.exec.selector` (`0x2213bc0b`):
```solidity
function exec(address operator, address token, uint256 amount, address payable target, bytes calldata data)
```
`AllowanceHolder.exec` is a generic transient-allowance forwarder: `AgentOSExecutor` only verifies that `AllowanceHolder.exec` is called, **not** that `target` inside `exec` is an official `0x Settler` contract.

While user approvals and `AgentOSExecutor` stray balances remain completely safe (because `msg.sender` to `target` is `AllowanceHolder`, and `AgentOSRouter` enforces `minAmountOut`), this has two important security implications for an AI Agent DEX environment:
1. **Slippage Skimming on Untrusted `callData`:** If an AI agent, wallet policy, or frontend only validates `SwapParams` (`sourceId == "0x"`, `tokenIn`, `tokenOut`, `amountIn`, `minAmountOut`), a compromised/MITM quote source or prompt-injected payload can point `exec`'s `target` at an attacker contract that fills the swap on a DEX, skims 100% of the user's slippage buffer (`actualOut - minAmountOut`), and returns exactly `minAmountOut`.
2. **Analytics / Event Spoofing:** `Swapped(..., sourceId = "0x", ...)` does not prove `0x` routed the trade; any caller can invoke arbitrary external contracts under `sourceId = "0x"` as long as `minAmountOut` is satisfied.

#### Recommendation
1. Ensure AI agents and frontends treat `callData` as security-critical: verify quote origin/integrity from the AgentOS gateway and enforce tight `minAmountOut` slippage bounds derived from independent price feeds where possible.
2. Off-chain indexers should not treat `Swapped` events alone as authenticated `0x` volume without cross-referencing `quoteId` or `0x` Settler logs.

---

### [LOW-04] Upfront Fee Is Charged on Gross `amountIn` and Not Refunded Proportionally on Partial Fills

- **Severity:** Low
- **Status:** Open (By Design)
- **Location:** `src/AgentOSRouter.sol:119, 155, 171`, `src/AgentOSExecutor.sol:210-213`

#### Description
`AgentOSRouter` deducts `feeAmount = (p.amountIn * feeBps) / 10_000` upfront and immediately transfers it to `feeRecipient` before calling `AgentOSExecutor.execute`. If the aggregator consumes less than `netAmount` and refunds `refunded` input tokens back to `msg.sender` (while still meeting `p.minAmountOut`), the caller pays protocol fees on the unspent refunded portion as well.

#### Recommendation
Ensure the off-chain gateway only constructs exact-in quotes consuming the full `netAmount` (or clearly document that fees apply to gross `amountIn` regardless of partial aggregator fills).

---

### [LOW-05] Share-Based Rebasing Tokens (e.g., `stETH`) Unpredictably Revert with `InsufficientInput`

- **Severity:** Low
- **Status:** Open (Gateway Token Filter)
- **Location:** `src/AgentOSRouter.sol:176-180`

#### Description
To block fee-on-transfer input tokens from silently tapping stray balances on `AgentOSExecutor`, `_collectAndExecute` enforces an exact balance-delta check:
```solidity
uint256 executorBefore = IERC20(p.tokenIn).balanceOf(address(executor));
IERC20(p.tokenIn).safeTransferFrom(msg.sender, address(executor), netAmount);
if (IERC20(p.tokenIn).balanceOf(address(executor)) - executorBefore < netAmount) {
    revert InsufficientInput();
}
```
Share-based rebasing tokens (such as Lido `stETH` or rebasing yield tokens) convert token amounts to internal shares and back on transfer, frequently rounding down the recipient's credited balance by `1` or `2` wei. Consequently, selling such tokens through `AgentOSRouter` will frequently revert with `InsufficientInput()`.

#### Recommendation
Maintain rebasing/share-rounding tokens alongside fee-on-transfer tokens on the gateway's exclusion list (or route users through non-rebasing wrappers such as `wstETH`).

---

### [INFO-01] Auto-Forwarding Smart Contract `recipient` Breaks Balance-Delta Measurement

- **Severity:** Informational
- **Location:** `src/AgentOSRouter.sol:120, 127`

#### Description
`AgentOSRouter.swap` measures delivered output via `_balanceOf(p.tokenOut, p.recipient) - recipientBefore`. If `p.tokenOut == NATIVE` (or an ERC-777/ERC-1363 token with receiver hooks) and `p.recipient` is a smart contract that automatically sweeps incoming funds to another wallet inside `receive()` (common in CEX deposit contracts and payment splitters), its balance after `_collectAndExecute` will be `0` (reverting with `InsufficientOutput`) or lower than `recipientBefore` if pre-existing funds were also swept (reverting with `Panic(0x11)` arithmetic underflow).

---

### [INFO-02] Smart Contract `msg.sender` Without Payable `receive()` Reverts on Native Dust Refunds

- **Severity:** Informational
- **Location:** `src/AgentOSRouter.sol:163-165`, `src/AgentOSExecutor.sol:210-213`

#### Description
When `p.tokenIn == NATIVE`, `AgentOSRouter` always sets `refundTo = msg.sender` even when `p.recipient` is a different address. If an AI agent smart account, vault, or module without a `receive() external payable` function calls `swap{value: amountIn}` and the aggregator leaves even `1 wei` of unspent native dust, `AgentOSExecutor` calls `msg.sender.call{value: refunded}("")` and the entire swap reverts with `NativeTransferFailed()`. Smart contract callers selling `NATIVE` should always implement `receive() external payable`.

---

### [INFO-03] Fee Floor Rounding Enables Zero-Fee Micro-Swaps on Low-Decimal Tokens

- **Severity:** Informational
- **Location:** `src/AgentOSRouter.sol:119`

#### Description
`feeAmount = (p.amountIn * feeBps) / 10_000` rounds down to `0` whenever `p.amountIn < 10_000 / feeBps` (e.g., `< 500` base units at `20 bps`). On 2-decimal tokens (such as `GUSD` or `EURS`), any swap of `499` base units (`$4.99`) pays `0` fee. On low-gas L2 chains (Base, Robinhood Chain), a batching contract could split swaps into `< 500` base-unit chunks to avoid fees on low-decimal or high-value-per-unit tokens.

---

### [INFO-04] Unconditional `forceApprove(approveTo, 0)` Adds Gas Overhead & Blocks Zero-Approve-Reverting Tokens on Full Fills

- **Severity:** Informational
- **Location:** `src/AgentOSExecutor.sol:197-199`

#### Description
After `source.callTo.call(...)`, `AgentOSExecutor` unconditionally executes `IERC20(tokenIn).forceApprove(source.approveTo, 0)`. In standard exact-in swaps where the aggregator spends the entire `amountIn` allowance, the remaining allowance is already `0`. Checking `if (IERC20(tokenIn).allowance(address(this), source.approveTo) != 0)` before calling `forceApprove(..., 0)` saves a state-modifying external call and `Approval` event on ~99.9% of ERC-20 swaps and allows tokens that revert on `approve(spender, 0)` to succeed whenever the full input is consumed.

---

### [INFO-05] Cancun EVM Opcode Dependency Constrains Identical-Address Multi-Chain Expansion

- **Severity:** Informational
- **Location:** `foundry.toml:14`, `src/AgentOSRouter.sol:9`, `src/AgentOSExecutor.sol:6`

#### Description
Compiling with `solc 0.8.28` and `evm_version = "cancun"` alongside `ReentrancyGuardTransient` emits EIP-1153 (`TLOAD`, `TSTORE`), EIP-5656 (`MCOPY`), and EIP-3855 (`PUSH0`) opcodes. While Base (`8453`) and Robinhood Chain (`4663`) support these opcodes, deploying the same bytecode to any EVM chain lacking Cancun support will cause `swap()` to immediately revert with `InvalidOpcode`, and recompiling for an older EVM target will alter the deterministic `CREATE2` addresses of both `AgentOSRouter` and `AgentOSExecutor`.

---

### [INFO-06] Missing `weth` Code Check in `AgentOSWrapAdapter` Constructor & Non-Idempotent `Deploy.s.sol`

- **Severity:** Informational
- **Status:** **Partially Resolved** in commit `9c7ce15` (`Deploy.s.sol` idempotency fixed)
- **Location:** `src/AgentOSWrapAdapter.sol:35-37`, `script/Deploy.s.sol:62-133`

#### Description & Fix Verification (`9c7ce15`)
1. **Constructor Validation (Open / Mitigated by Script):** `AgentOSWrapAdapter`'s constructor accepts `weth_` without asserting `weth_.code.length != 0` on-chain, relying on `Deploy.s.sol:60` (`require(weth.code.length != 0, ...)`).
2. **Deployment Idempotency (Resolved in `9c7ce15`):** `Deploy.s.sol` now precomputes `predictedRouter` and `predictedAdapter` via `vm.computeCreate2Address(...)`, skips `CREATE2` deployment when code is already present at the deterministic address, and uses `_addSourceOnce(...)` to skip already-registered sources while asserting that `status == Active`, `callTo == target`, `approveTo == target`, and all expected selectors are allowed. Note that because `AgentOSExecutor` bytecode changed in `9c7ce15`, the deterministic `Router` and `Executor` `CREATE2` addresses changed relative to earlier dry-runs in `broadcast/` — re-run the dry-run script to record the updated addresses before mainnet broadcast.

---

## 4. Comprehensive Revert Matrix (Question 3 Reference)

Below is the complete list of conditions under which `AgentOSRouter.swap()` (and source management) will revert:

| # | Category | Condition | Revert Error / Behavior |
|---:|---|---|---|
| 1 | Validation | `block.timestamp > p.deadline` (`block.timestamp == p.deadline` succeeds) | `AgentOSRouter.Expired()` |
| 2 | Validation | `p.amountIn == 0` | `AgentOSRouter.ZeroAmount()` |
| 3 | Validation | `p.minAmountOut == 0` | `AgentOSRouter.ZeroMinAmountOut()` |
| 4 | Validation | `p.tokenIn == p.tokenOut` | `AgentOSRouter.SameToken()` |
| 5 | Validation | `p.recipient` is `address(0)`, `address(router)`, or `address(executor)` | `AgentOSRouter.InvalidRecipient()` |
| 6 | Validation | `p.tokenIn == NATIVE` and `msg.value != p.amountIn` | `AgentOSRouter.InvalidValue()` |
| 7 | Validation | `p.tokenIn != NATIVE` and `msg.value != 0` | `AgentOSRouter.InvalidValue()` |
| 8 | Validation | Caller passes `p.amountIn > type(uint256).max / feeBps` (e.g., `type(uint256).max` when `feeBps > 1`) | `Panic(0x11)` arithmetic overflow |
| 9 | State / Access | Router is paused via `owner` or `guardian` | `Pausable.EnforcedPause()` |
| 10 | Reentrancy | Any callback (aggregator, ERC-777 hook, native `receive()`) reenters `Router.swap` or `Executor.execute`/`rescue` | `ReentrancyGuardReentrantCall()` |
| 11 | Registry | `p.sourceId` was never added (`None`), temporarily disabled (`Disabled` via `disableSource`), or permanently removed (`Removed` via `removeSource`) | `AgentOSExecutor.SourceNotActive()` |
| 12 | Registry | `callData.length < 4` or `bytes4(callData[:4])` is not whitelisted for `p.sourceId` | `AgentOSExecutor.SelectorNotAllowed(selector)` |
| 13 | Slippage | Recipient's `tokenOut` balance delta `< p.minAmountOut` | `AgentOSRouter.InsufficientOutput(actual, min)` |
| 14 | Aggregator | Underlying DEX pool / `0x` route fails (expired quote, insufficient liquidity, hook revert) | Bubbles exact revert bytes from `source.callTo` |
| 15 | Wrap / Unwrap | Caller encodes gross `amountIn` instead of `amountIn - feeAmount` in `AgentOSWrapAdapter.withdraw(amount)`, or sets `minAmountOut > amountIn - feeAmount` on wrap/unwrap | ERC-20 insufficient allowance revert or `InsufficientOutput` |
| 16 | Token Quirks | `p.tokenIn` is a **fee-on-transfer** token | `AgentOSRouter.InsufficientInput()` |
| 17 | Token Quirks | `p.tokenOut` is a **fee-on-transfer** token and quote slippage only accounted for 1 hop instead of 2 (`Source -> Executor -> recipient`) | `AgentOSRouter.InsufficientOutput(...)` |
| 18 | Token Quirks | `p.tokenIn` is a **share-based rebasing token** (e.g., `stETH`) that rounds down by 1–2 wei on `transferFrom` | `AgentOSRouter.InsufficientInput()` |
| 19 | Token Quirks | `p.tokenIn` reverts on `approve(spender, 0)` | `SafeERC20FailedOperation(tokenIn)` or token revert |
| 20 | Token Quirks | `msg.sender`, `p.recipient`, **or `feeRecipient`** is blacklisted/frozen on `tokenIn`/`tokenOut` (e.g., USDC, USDT, USDG), or token is paused | Token blacklist/pause revert |
| 21 | Token Quirks | Dual-address/aliasing token (e.g., native coin + native ERC-20 precompile mirror) swapped with `p.recipient == msg.sender`, or negative rebase on `tokenOut` mid-tx | `Panic(0x11)` arithmetic underflow or `InsufficientOutput` |
| 22 | Native ETH | `feeRecipient` is a contract that rejects native ETH (when `p.tokenIn == NATIVE` and `feeAmount > 0`) | `AgentOSRouter.NativeTransferFailed()` |
| 23 | Native ETH | `p.recipient` rejects native ETH (when `p.tokenOut == NATIVE`), **or** smart-contract `msg.sender` rejects a partial-fill native refund (`refunded > 0`) | `AgentOSExecutor.NativeTransferFailed()` |
| 24 | Smart Account / Mempool | `p.recipient` auto-forwards incoming ETH inside `receive()` (`InsufficientOutput` / `Panic(0x11)`); **or** `owner` calls `setFee()` while a swap is in-flight in the mempool, causing `netAmount` to diverge from the aggregator `callData` | `InsufficientOutput`, `Panic(0x11)`, or aggregator revert |

---

## 5. Conclusion

The `agent-os-dex-contracts` codebase at commit `9c7ce15` is clean, thoroughly tested (`84/84` offline unit, fuzz, and invariant suites passing), and architected around sound security boundaries. Separating user token approvals (`AgentOSRouter`) from arbitrary aggregator execution (`AgentOSExecutor`) eliminates the classic DEX router approval-draining class of exploits.

Commit `9c7ce15` properly resolved **[LOW-01]** (`approveTo` target validation), **[LOW-02]** (reversible `disableSource` / `enableSource` for guardian incident response vs. owner-only permanent `removeSource`), and **[INFO-06]** (idempotent `CREATE2` and source registration in `Deploy.s.sol`) without introducing regressions. Enforcing the off-chain gateway and token-filtering controls noted in **[LOW-03]** through **[LOW-05]** will complete readiness for production launch.
