# Smart Contract Security Audit Report — `AgentOSBridge`

- **Auditor:** Gemini 4 Carbon
- **Date:** November 22, 2026
- **Repository:** `agent-os-dex-contracts`
- **Commit Reviewed:** `add7caef61374180327177c19902396871df767d` (`main` after PR #8 / `f132ed1`)
- **Target Scope:** [`src/AgentOSBridge.sol`](../src/AgentOSBridge.sol) (`373` lines), alongside deployment and test context in [`script/DeployBridge.s.sol`](../script/DeployBridge.s.sol), [`test/unit/Bridge.t.sol`](../test/unit/Bridge.t.sol), [`test/fork/BridgeFork.t.sol`](../test/fork/BridgeFork.t.sol), and [`foundry.toml`](../foundry.toml)
- **Live Bridge Counterparties Verified:**
  - **Relay Protocol (`RelayDepository`):** `0x4cD00E387622C35bDDB9b4c962C136462338BC31` (Base `8453`, Robinhood Chain `4663`, Arbitrum One `42161`)
  - **Across Protocol (`PrefundedAdapter` / `AcrossStore`):** `0x794dBdbDBFd3f8A3b887F4513bf5FF29edD04a94` (Base `8453`, Robinhood Chain `4663`, Arbitrum One `42161`)
- **Compiler & EVM Target:** Solidity `0.8.28`, EVM `cancun` (`optimizer = true`, `optimizer_runs = 10000`, `bytecode_hash = "none"`, `cbor_metadata = false`)
- **Dependencies:** OpenZeppelin Contracts `v5.4.0`

---

## Trust Model & Audit Assumptions

Per the engagement scope, this review evaluates `AgentOSBridge` under the following explicit trust assumptions:
1. **Trusted Bridge Protocols:** Across Protocol (`PrefundedAdapter` at `0x794d…04a94`) and Relay (`RelayDepository` at `0x4cD0…BC31`) operate honestly according to their deployed smart contracts and off-chain relayer/refund rules.
2. **Trusted Off-Chain Stack:** `agentos-dex-api` and `agentos-dex-frontend` are trusted not to intentionally serve malicious quotes or spoofed `orderId`s.

Within this trust boundary, the audit still rigorously models **permissionless on-chain adversaries** (MEV bots, mempool front-runners, griefers, malicious token deployers), **smart-contract wallet interactions** (Safe, ERC-4337, EIP-7702), **non-standard ERC-20 behaviors**, **operational/admin race conditions**, and **accidental integration edge cases** between `AgentOSBridge`, `agentos-dex-api`, `RelayDepository`, and `PrefundedAdapter`.

---

## Executive Summary

`AgentOSBridge` is a minimalist, immutable (`no-proxy`) fee-collecting deposit router for intent-based cross-chain bridges. Unlike `AgentOSRouter` + `AgentOSExecutor`—which must isolate untrusted aggregator calldata in a separate execution sandbox—**`AgentOSBridge` forwards zero arbitrary calldata**. Instead, each registered source is bound to an immutable `(target, SourceKind)` pair supporting exactly two typed call shapes (`RelayDepository` and `AcrossStore`), constructed entirely by `AgentOSBridge` itself.

**Overall Assessment: Strong security posture — 0 Critical, 0 High, and 0 Medium vulnerabilities were identified.** Across `5` Low and `5` Informational findings, user standing approvals and stray contract balances are strictly isolated from third-party attackers and even from a compromised `owner` key.

### Direct Answers to the Four Audit Criteria

#### 1. Is the contract secure? (`Contracts có đảm bảo security hay không?`)
**Yes — `AgentOSBridge` is securely architected and materially simpler to reason about than a generic router:**
- **Zero Arbitrary Calldata Execution:** `AgentOSBridge` has no `.call(arbitraryData)`, no `delegatecall`, and no external execution hooks other than ERC-20 token transfers, native fee transfers to `feeRecipient`, and hardcoded interface calls to `IRelayDepository` or `IAcrossStore`.
- **Strict Approval Isolation:** Every `safeTransferFrom` pulls exclusively from `msg.sender` (`L228`, `L234`). Allowances granted by `AgentOSBridge` to `source.target` equal `netAmount` and are cleared back to `0` (`L249`) if not fully consumed.
- **Exact Quote-Fee Binding (`NetAmountMismatch`):** Unlike `AgentOSRouter`, `AgentOSBridge` checks `netAmount == p.netAmount` on-chain (`L179`). If `feeBps` changes while a user transaction is in flight, `bridge()` reverts cleanly rather than under-funding or over-funding a fixed bridge order or charging an unexpected fee.
- **Hardened Governance & Emergency Controls:** Ownership uses `Ownable2Step` with `renounceOwnership()` disabled (`L354`), protocol fees are hard-capped at an immutable `MAX_FEE_BPS = 100` (`1%`), source IDs are write-once (`SourceExists`), and a `guardian` role can `pause()` or temporarily `disableSource(id)` without being able to unpause, re-enable, or permanently burn canonical source IDs.
- **Byte-for-Byte Deposit Equivalence:** Live fork tests across Base, Robinhood Chain, and Arbitrum One confirm that deposits routed through `AgentOSBridge` emit the **exact same on-chain bridge events** (`RelayNativeDeposit`, `RelayErc20Deposit`, `PrefundingStored`) as direct user deposits.

#### 2. Are there bugs that can cause reverts or user fund loss? (`Có lỗi gì có khả năng gây ra revert, mất tiền của user hay không?`)
**No bug allows direct theft of user funds, and failed deposits roll back atomically.** However, three integration/timing scenarios can cause **fee loss, stuck origin-chain refunds, or duplicate order funding**, and `22` specific conditions cause transactions to **revert**:
- **Potential Value-Loss / Stuck-Refund Scenarios (Non-Revert):**
  1. **Depositing Into an Expired Bridge Quote (`[LOW-01]`):** Neither `RelayDepository` nor `AcrossStore` (`PrefundedAdapter`) checks quote expiry on-chain during deposit. If `p.deadline` is set looser than the underlying Across/Relay quote expiry and a user (e.g., a multisig or hardware wallet) signs late, `AgentOSBridge` still deducts `feeAmount` (non-refundable) and locks `netAmount` into an expired order requiring asynchronous off-chain refund (`AcrossStore.refundAdmin` / Relay allocator).
  2. **Smart-Contract `msg.sender` Without Payable `receive()` (`[LOW-02]`):** A smart contract or vault without `receive() external payable` can successfully deposit `NATIVE` ETH through `AgentOSBridge`. However, if the cross-chain order later fails or expires, origin-chain native ETH refunds from `AcrossStore.refundAdmin` or `RelayDepository.execute` back to `msg.sender` will **revert**, stranding the ETH in the bridge contract.
  3. **Duplicate Funding of the Same Across `orderId` From Two Different Wallets (`[LOW-03]`):** `_funded[msg.sender][sourceId][orderId]` blocks same-wallet retries (`OrderAlreadyFunded`). However, Across's live `PrefundedAdapter` accumulates `storedFunding[witness][token] += amount` and sweeps the **entire** balance to the step's committed recipient in `_deliver()`. Funding the same `orderId` from two distinct `msg.sender` addresses will either donate the second deposit as surplus or leave it stranded awaiting `refundAdmin`.
  4. **Accidental Direct Transfers to `AgentOSBridge`:** Direct native ETH transfers are rejected on-chain (`no receive()/fallback()`), and accidental ERC-20 transfers (or force-sent ETH) are **recoverable by `owner` via `rescue()`** (`L341`).
- **Revert Scenarios:** Cataloged in full in **Section 4 (Comprehensive Revert Matrix)**, including fee changes in flight (`NetAmountMismatch`), same-caller retries (`OrderAlreadyFunded`), fee-on-transfer and share-based rebasing tokens (`InsufficientInput` / `DepositIncomplete`, **[LOW-05]**), and `feeRecipient` rejecting native ETH or being blacklisted on `USDC`/`USDT` (**[LOW-04]**).

#### 3. Are there any overflow or underflow bugs? (`Có lỗi gì gây overflow không?`)
**No — zero exploitable arithmetic overflow or underflow vulnerabilities exist:**
- `AgentOSBridge.sol` is compiled with **Solidity `0.8.28`** and contains **zero `unchecked` blocks** and **zero inline assembly blocks**. Every arithmetic operation has compiler-enforced overflow/underflow checks (`Panic(0x11)`).
- Across all three arithmetic expressions in the contract:
  1. `uint256 feeAmount = (p.amountIn * feeBps) / BPS_DENOMINATOR;` (`L174`): Since `feeBps <= 100`, `p.amountIn * feeBps` cannot overflow for any realistic token amount (`p.amountIn <= type(uint256).max / 100 ≈ 1.157 × 10^75`). Passing a sentinel like `type(uint256).max` when `feeBps > 1` safely reverts with `Panic(0x11)` before any state mutation or transfer.
  2. `netAmount = p.amountIn - feeAmount;` (`L175`): Since `p.amountIn >= 1` (`L164`) and `feeBps <= 100 < 10_000`, `0 <= feeAmount <= p.amountIn / 100 < p.amountIn`. Subtraction **never underflows**, and **`netAmount >= 1` holds strictly for every valid call** (even `p.amountIn == 1` at `feeBps == 100` yields `feeAmount = 0, netAmount = 1`).
  3. `token.balanceOf(address(this)) - held < netAmount` (`L235`): For any standard or fee-on-transfer token, `balanceOf(address(this)) >= held`. Even a malicious/negative-rebasing token shrinking its balance during `transferFrom` safely reverts the transaction via `Panic(0x11)`.

#### 4. Can the contract be exploited to attack users? (`Có thể bị lợi dụng để tấn công user sử dụng contract không?`)
**No on-chain attacker can steal user approvals, front-run/grief user `orderId`s into reverting, sandwich `bridge()` calls, or extract stray balances:**
- **Standing Approvals Cannot Be Stolen:** `safeTransferFrom` only ever specifies `from = msg.sender`. Even if `owner` were compromised, canonical source IDs (`"relay"`, `"across"`) cannot be overwritten (`SourceExists`), fees cannot exceed `1%`, and front-running a user with `setFee(100)` causes the user's transaction to safely revert (`NetAmountMismatch`) rather than overpaying.
- **Mempool `orderId` Griefing / Front-Running DoS Is Blocked:**
  - *Via `AgentOSBridge`:* Because `_funded` is keyed per caller (`_funded[msg.sender][p.sourceId][p.orderId]`), an attacker front-running a victim's `orderId` with `1 wei` or a dummy ERC-20 only marks `_funded[attacker][...]` and **cannot** trigger `OrderAlreadyFunded()` for the victim.
  - *Directly on `AcrossStore` / `RelayDepository`:* Verified against the live Sourcify source code of `PrefundedAdapter.sol` and `RelayDepository.sol`: front-running `AcrossStore.store(orderId, token, 1)` increments `storedFunding[orderId][token]` to `netAmount + 1 >= minAmount` (neither `store` nor `_deliver` reverts; the attacker merely loses `1 wei`), and `RelayDepository` has no per-`id` lock.
- **Origin-Chain Sandwiching Does Not Apply:** `AgentOSBridge` performs no AMM swap; amounts are fixed by `p.amountIn` and `p.netAmount`.
- **Reentrancy Is Blocked:** Both `bridge()` and `rescue()` use `ReentrancyGuardTransient` (`nonReentrant`), and `_funded` is written before external calls (Checks-Effects-Interactions).
- **Off-Chain Event Caveat (`[INFO-02]`):** `Bridged` event fields (`token`, `recipient`, `destinationChainId`, `orderId`) are caller-supplied and unverified against the off-chain quote. Off-chain indexers, points systems, or payment listeners must cross-check `orderId` against Relay/Across records rather than trusting `Bridged` alone.

---

## 1. Test, Coverage & On-Chain Counterparty Verification

### Automated Test Execution (Foundry `1.5.1`, Verified Fresh on 2026-11-22)

1. **Offline Unit, Fuzz & Invariant Suites:**
   ```bash
   FORK_RPC_8453= FORK_RPC_4663= FORK_RPC_42161= \
     forge test --offline --no-match-path 'test/fork/*' --summary
   ```
   - `BridgeTest` (`test/unit/Bridge.t.sol`): **`50 / 50` passed** (`0` failed), including `testFuzz_feeSplit` (`512` runs).
   - Full repository regression (`RouterSwapTest` `34`, `AdminTest` `43`, `InvariantsTest` `7`): **`134 / 134` passed** (`0` failed).

2. **Live Fork Suite Against Deployed `RelayDepository` & `AcrossStore`:**
   ```bash
   FORK_RPC_8453=https://mainnet.base.org \
   FORK_RPC_4663=https://rpc.mainnet.chain.robinhood.com \
   FORK_RPC_42161=https://arb1.arbitrum.io/rpc \
     forge test --match-path 'test/fork/BridgeFork.t.sol' --summary
   ```
   - `BaseBridgeForkTest` (`8453`): **`7 / 7` passed** (`NATIVE`, `USDC`, `USDT`, `WETH` across Relay & Across).
   - `ArbitrumBridgeForkTest` (`42161`): **`7 / 7` passed** (`NATIVE`, `USDC`, `USDT`, `WETH` across Relay & Across).
   - `RobinhoodBridgeForkTest` (`4663`): **`5 / 5` passed**, `2` skipped (Robinhood Chain has no canonical `USDT`; `NATIVE`, `USDG`, `WETH` passed).

3. **Code Coverage (`forge coverage --match-contract BridgeTest`):**

   | File | Lines | Statements | Branches | Functions |
   |---|---:|---:|---:|---:|
   | `src/AgentOSBridge.sol` | **100.00%** (95/95) | **99.21%** (126/127) | **97.22%** (35/36) | **100.00%** (19/19) |

4. **Live On-Chain Counterparty Inspection (Base `8453`, Robinhood `4663`, Arbitrum `42161`):**
   - `AgentOSBridge` deterministic `CREATE2` address (dry-run verified with `SALT = keccak256("agentos.bridge.v1")`, `owner = 0x335d…82d8`, `feeRecipient = 0xdB79…282c`, `feeBps = 5`): `0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20` (currently undeployed on all three mainnets).
   - Neither `RelayDepository` (`0x4cD0…BC31`) nor Across `PrefundedAdapter` (`0x794d…04a94`) is an EIP-1967 upgradeable proxy (`slot 0x3608…2bbc == 0x0`). `PrefundedAdapter` shares identical runtime bytecode (`0xee89…097e`) across all three chains; `RelayDepository` differs only in its immutable Solady EIP-712 `_cachedChainId`.

---

## 2. Summary of Findings

| ID | Severity | Title | Location | Status |
|---|---|---|---|---|
| **LOW-01** | Low | `p.deadline` is not bound on-chain to the bridge quote expiry, risking non-refundable fee loss and manual refund delays on late signing | `AgentOSBridge.sol:163, 216-220, 238-242` | Open (Gateway Control) |
| **LOW-02** | Low | Smart-contract callers (`msg.sender`) without a payable `receive()` can deposit `NATIVE` ETH but will revert origin-chain refunds | `AgentOSBridge.sol:207-221` | Open (Wallet / API Guard) |
| **LOW-03** | Low | Cross-wallet duplicate funding of the same Across `orderId` bypasses `_funded` and is swept as surplus by `PrefundedAdapter._deliver` | `AgentOSBridge.sol:185-186, 241` | Open (By Design / API Guard) |
| **LOW-04** | Low | Operational deployment gaps: unset `guardian` and EOA `feeRecipient` exposure to EIP-7702 delegation or token blacklisting DoS | `DeployBridge.s.sol:47-80`, `AgentOSBridge.sol:212, 228` | Open (Operational) |
| **LOW-05** | Low | Share-based rebasing tokens (e.g., `stETH`) unpredictably revert with `InsufficientInput` or `DepositIncomplete` across two hops | `AgentOSBridge.sol:233-235, 248` | Open (Gateway Token Filter) |
| **INFO-01** | Informational | Quoting Across or Relay with `address(AgentOSBridge)` as refund recipient permanently bricks native ETH refunds | `AgentOSBridge.sol:49` (no `receive()`) | Informational |
| **INFO-02** | Informational | `Bridged` event fields (`token`, `recipient`, `destinationChainId`, `orderId`) are unauthenticated even when `token` is genuine | `AgentOSBridge.sol:86-88, 194-204` | Informational |
| **INFO-03** | Informational | Fee floor rounding (`< 2,000` base units at `5 bps`) and non-lossy direct bridge calls allow fee bypass | `AgentOSBridge.sol:174` | Informational |
| **INFO-04** | Informational | Minor test gaps (`rescue` native revert branch `L345`, zero-fee `NATIVE` bridge `L211`, `Disabled -> Removed` `L291`, and bridge invariants) | `test/unit/Bridge.t.sol`, `test/invariant/` | Informational |
| **INFO-05** | Informational | Cancun EVM opcode dependency (`TLOAD`/`TSTORE`, `MCOPY`, `PUSH0`) and hardcoded chain-ID allowlist in `DeployBridge.s.sol` | `foundry.toml:14`, `DeployBridge.s.sol:51-54` | Informational |

---

## 3. Detailed Findings & Recommendations

### [LOW-01] `p.deadline` Is Not Bound On-Chain to Bridge Quote Expiry, Risking Non-Refundable Fee Loss & Manual Refund Delays

- **Severity:** Low (Integration / Timing)
- **Location:** `src/AgentOSBridge.sol:163, 216-220, 238-242`

#### Description
`AgentOSBridge.bridge` enforces `if (block.timestamp > p.deadline) revert Expired();` (`L163`) before transferring `feeAmount` to `feeRecipient` and depositing `netAmount` into `RelayDepository` or `AcrossStore` (`PrefundedAdapter`).

Direct inspection of the verified on-chain source code of `RelayDepository` (`0x4cD0…BC31`) and Across's `PrefundedAdapter` (`0x794d…04a94`) confirms that **neither target contract validates whether `orderId` / `witness` corresponds to an active, unexpired quote at deposit time**:
- `RelayDepository.depositNative` / `depositErc20` unconditionally accepts funds and emits a deposit log.
- `PrefundedAdapter.store` unconditionally pulls tokens into `storedFunding[witness][token]` and emits `PrefundingStored`.

If `agentos-dex-api` sets `p.deadline` to a generic UI window (e.g., `now + 20 minutes`) while the underlying Relay or Across quote expires in `60–120 seconds`, any slow-signing user (such as a 2-of-3 Safe multisig, hardware wallet, or delayed L2 bundle) whose transaction lands between `quoteExpiry` and `p.deadline` will:
1. Permanently pay `feeAmount` to `feeRecipient`.
2. Lock `netAmount` into an expired bridge order that will not fill on the destination chain and must be recovered asynchronously off-chain (on Across, requiring an admin with `ADMIN_REFUND_FACILITATOR_ROLE` to execute `refundAdmin`).

#### Recommendation
In `agentos-dex-api`, always clamp `BridgeParams.deadline` strictly at or below the underlying bridge quote's deposit/fill deadline minus a safety buffer (e.g., `p.deadline = min(requestedDeadline, quoteDepositDeadline - 15 seconds)`), so delayed transactions revert cleanly on-chain with `Expired()` before moving any user funds or fees.

---

### [LOW-02] Smart-Contract Callers (`msg.sender`) Without Payable `receive()` Can Deposit `NATIVE` ETH But Will Revert Origin-Chain Refunds

- **Severity:** Low (Smart Account Compatibility)
- **Location:** `src/AgentOSBridge.sol:207-221`

#### Description
When bridging `NATIVE` ETH (`p.token == NATIVE`), `AgentOSBridge._bridgeNative` requires `msg.value == p.amountIn` (`L210`), forwards `feeAmount` to `feeRecipient`, and forwards `netAmount` to `RelayDepository` (with `depositor = msg.sender`) or `AcrossStore`. Because `AgentOSBridge` never sends ETH back to `msg.sender`, a smart-contract caller (such as an AI agent vault, module, or custom contract account) **without** a `receive() external payable` function (or with gas-heavy logic in `receive()`) will succeed when calling `bridge{value: amountIn}(p)`.

However, if the cross-chain order subsequently expires or fails on the destination chain:
- Across's `PrefundedAdapter.refundAdmin` refunds native ETH via `(bool ok,) = to.call{value: amount}(""); if (!ok) revert NativeTransferFailed();` (`PrefundedAdapter.sol:81-84`).
- Relay's `RelayDepository.execute` refunds native ETH via `c.to.call{value: c.value}(c.data)` (`RelayDepository.sol:161-169`).

If `msg.sender` (used as `depositor` / `refundTo` / `origin.depositor`) rejects incoming native ETH, the origin-chain refund transaction will **revert**, stranding the user's native ETH inside `AcrossStore` or `RelayDepository`. Additionally, if a smart-contract wallet (Safe / ERC-4337) sets `recipient = msg.sender` on `destinationChainId` where that smart account is not deployed at the same address, destination payouts can land at an uncontrolled address.

#### Recommendation
1. Document for smart-account / AI-agent integrators that any contract calling `AgentOSBridge.bridge` with `p.token == NATIVE` must implement an non-reverting `receive() external payable`.
2. In `agentos-dex-frontend` and `agentos-dex-api`, warn or require an explicit destination address confirmation when `userWallet.code.length > 0` on the origin chain and `recipient == userWallet` has no code on `destinationChainId`.

---

### [LOW-03] Cross-Wallet Duplicate Funding of the Same Across `orderId` Bypasses `_funded` and Is Swept as Surplus by `PrefundedAdapter._deliver`

- **Severity:** Low (Protocol Integration)
- **Location:** `src/AgentOSBridge.sol:185-186, 241`

#### Description
To protect users against accidental retries without enabling mempool front-running DoS, `AgentOSBridge` records funded orders per `(msg.sender, sourceId, orderId)`:
```solidity
if (_funded[msg.sender][p.sourceId][p.orderId]) revert OrderAlreadyFunded();
_funded[msg.sender][p.sourceId][p.orderId] = true;
```
Keying `_funded` by `msg.sender` is **the correct on-chain design choice**: if `_funded` were global (`_funded[sourceId][orderId]`), any attacker could deploy a zero-cost dummy ERC-20 token, front-run every mempool `bridge()` call with `amountIn = 1` under the victim's `orderId`, and DoS all users of `AgentOSBridge`.

However, verified source code of Across's `PrefundedAdapter.sol` (`L51, 62-72`) reveals an important subtlety if the **same** Across `orderId` is ever funded twice from **two different `msg.sender` addresses** (for example, a multi-wallet trading agent retrying a pending quote from a secondary wallet, or a user calling `AcrossStore.store` directly and then retrying via `AgentOSBridge`):
- `PrefundedAdapter.store` adds the second deposit onto `storedFunding[witness][token] += amount`.
- When Across executes `_deliver`, it clears `storedFunding[witness][token] = 0` and transfers the **entire accumulated balance** (both deposits) to the step's committed recipient while fulfilling only the single destination-chain payout—or, if `_deliver` already ran, leaves the second deposit orphaned in `storedFunding` until `refundAdmin`.

#### Recommendation
Keep `_funded` keyed by `msg.sender` on-chain, and enforce in `agentos-dex-api` / agent SDKs that:
1. Every bridge quote / `orderId` is strictly single-use and bound to a single `sender` wallet; retrying from a different wallet must always fetch a fresh quote (`orderId`).
2. Before submitting an `"across"` transaction (or during pre-broadcast simulation), optionally check `IAcrossStore(ACROSS_STORE).storedFunding(orderId, token == NATIVE ? address(0) : token) == 0` so an already-funded Across order is never double-funded across wallets.

---

### [LOW-04] Operational Deployment Gaps: Unset `guardian` and EOA `feeRecipient` Exposure to EIP-7702 / Token-Blacklist DoS

- **Severity:** Low (Operational)
- **Location:** `script/DeployBridge.s.sol:47-80`, `src/AgentOSBridge.sol:212-213, 228`

#### Description
1. **Unset `guardian` & Two-Step Handover Window:** `DeployBridge.s.sol` deploys `AgentOSBridge` with `AGGREGATOR_OWNER` (deployer EOA) as initial owner so it can call `addSource("relay", ...)` and `addSource("across", ...)`, leaving `guardian == address(0)` and requiring manual `transferOwnership(safe)` + `acceptOwnership()` afterwards. Without a configured `guardian` hot key, emergency `pause()` or `disableSource()` on a compromised bridge API or upstream incident requires assembling a 2-of-3 Safe transaction on every chain.
2. **EOA `feeRecipient` Availability Coupling:** Dry-run deployment artifacts configure `feeRecipient` as EOA `0xdB79…282c` (also one of the 2-of-3 Safe signers on `AgentOSRouter`).
   - On `NATIVE` bridges (`feeAmount > 0`), `feeRecipient.call{value: feeAmount}("")` (`L212`) reverts the entire bridge with `NativeTransferFailed()` if that EOA ever sets an EIP-7702 delegation that rejects ETH or reverts.
   - On ERC-20 bridges (`feeAmount > 0`), `token.safeTransferFrom(msg.sender, feeRecipient, feeAmount)` (`L228`) reverts every bridge of `USDC`/`USDT`/`USDG` if `feeRecipient` is ever frozen/blacklisted on that token, until `owner` calls `setFeeRecipient`.

#### Recommendation
1. Immediately after running `DeployBridge.s.sol` on each chain, complete `transferOwnership` -> `acceptOwnership` to the Safe and configure a dedicated `guardian` address (`setGuardian`) on all chains.
2. Use a dedicated fee-collection address (ideally a separate Safe or un-delegated treasury address not shared with Safe signers) and never attach a restrictive EIP-7702 delegation to `feeRecipient`.

---

### [LOW-05] Share-Based Rebasing Tokens (e.g., `stETH`) Unpredictably Revert Across Two Balance Checks

- **Severity:** Low (Token Compatibility)
- **Location:** `src/AgentOSBridge.sol:233-235, 248`

#### Description
`_bridgeErc20` performs two strict balance checks around `AgentOSBridge`'s intermediate custody:
```solidity
uint256 held = token.balanceOf(address(this));
token.safeTransferFrom(msg.sender, address(this), netAmount);
if (token.balanceOf(address(this)) - held < netAmount) revert InsufficientInput();
...
if (token.balanceOf(address(this)) != held) revert DepositIncomplete();
```
Share-based rebasing tokens (such as Lido `stETH` or rebasing yield stablecoins) convert token amounts to internal shares on transfer, routinely rounding by `±1–2 wei`. A `1 wei` downward rounding on Hop 1 (`msg.sender -> Bridge`) reverts with `InsufficientInput()`, while a `1 wei` upward rounding on Hop 1 or `1 wei` unspent dust on Hop 2 (`Bridge -> source.target`) leaves `balanceOf(address(this)) != held` and reverts with `DepositIncomplete()`. *(Note: Notice that `AgentOSBridge` cleanly improves on `AgentOSExecutor` `[INFO-04]` at `L249` by guarding `forceApprove(source.target, 0)` behind `allowance != 0`, avoiding unnecessary zero-approvals on standard tokens.)*

#### Recommendation
Exclude share-based rebasing tokens (alongside all fee-on-transfer tokens, including tokens that might tax only `Bridge -> source.target`) in `agentos-dex-api`, routing users via non-rebasing wrappers such as `wstETH` instead.

---

### [INFO-01] Quoting Across or Relay With `address(AgentOSBridge)` as Refund Recipient Permanently Bricks Native ETH Refunds

- **Severity:** Informational (Architectural Invariant)
- **Location:** `src/AgentOSBridge.sol:49`

#### Description
`AgentOSBridge` intentionally omits `receive() external payable` and `fallback()` (`test_plainCoinTransferIsRefused`) so stray native coin cannot accumulate in the contract. Consequently, if `agentos-dex-api` ever accidentally passed `address(AgentOSBridge)` as `refundTo` (Relay) or `origin.depositor` (Across)—for example, by copying the Router pattern where `AgentOSExecutor` is the aggregator taker/recipient—any native ETH refund from `RelayDepository` or `AcrossStore` to `AgentOSBridge` would **always revert** on-chain (`NativeTransferFailed` / `CallFailed`), permanently trapping the refund in the bridge contract. Ensure `agentos-dex-api` enforces an assertion `refundAddress != AGGREGATOR_BRIDGE && refundAddress == userAddress`.

---

### [INFO-02] `Bridged` Event Fields Are Unauthenticated Against the Underlying Order — Even for Genuine Tokens

- **Severity:** Informational
- **Location:** `src/AgentOSBridge.sol:44-48, 86-88, 194-204`

#### Description
As documented in NatSpec (`L44-48`), anyone can emit `Bridged` using a custom ERC-20 token under an arbitrary `orderId`. Beyond fake tokens, note that **even when `p.token` is genuine `USDC` or `NATIVE` ETH**, `p.recipient` and `p.destinationChainId` are never passed to `RelayDepository` or `AcrossStore`: a caller funding a real `100 USDC` order paying *themselves* on Chain X can pass `p.recipient = victimOrMerchant` and `p.destinationChainId = Chain Y` in `BridgeParams`, emitting a genuine `USDC` `Bridged` event naming `victimOrMerchant`. Downstream indexers, points/reward programs, and AI agents must treat `Bridged` strictly as a hint and verify actual order terms (`recipient`, `destinationChainId`, `status`) against Across/Relay APIs or destination fill logs.

---

### [INFO-03] Fee Floor Rounding (`< 2,000` Base Units at `5 bps`) and Non-Lossy Direct Bridge Calls

- **Severity:** Informational
- **Location:** `src/AgentOSBridge.sol:174`

#### Description
1. **Floor Rounding:** `feeAmount = (p.amountIn * feeBps) / 10_000` rounds to `0` when `p.amountIn < 10_000 / feeBps` (`< 2,000` base units at the default `5 bps`). While negligible on 6- and 18-decimal tokens (`< $0.002` USDC), `1,999` base units of 8-decimal `WBTC` (`0.00001999 BTC`) or 2-decimal tokens (`$19.99`) incur `0` protocol fee (though cross-chain bridge relayer fees make micro-splitting uneconomical).
2. **Direct Deposit Bypass:** Because quotes are addressed to the end user for `netAmount`, an advanced user who extracts `(orderId, netAmount)` from `agentos-dex-api` and calls `RelayDepository` or `AcrossStore` directly can skip the `5 bps` fee—importantly, **without losing or stranding their funds** (unlike direct calldata replay on `AgentOSRouter`).

---

### [INFO-04] Minor Unit Test & Stateful Invariant Coverage Gaps

- **Severity:** Informational
- **Location:** `src/AgentOSBridge.sol:211, 291, 345`, `test/unit/Bridge.t.sol`, `test/invariant/Invariants.t.sol`

#### Description
`Bridge.t.sol` (`50` tests) and `BridgeFork.t.sol` (`21` tests) are exceptionally thorough (`100%` line and function coverage). `forge coverage --report debug` identified three minor branch/state paths not yet exercised in unit tests, plus an opportunity to extend invariant testing:
1. **`rescue(NATIVE, rejectingRecipient, amount)` (`L345`):** The `if (!ok) revert NativeTransferFailed();` branch inside `rescue()` has `0` hits (the sole uncovered statement in `AgentOSBridge.sol`).
2. **Zero-fee `NATIVE` deposit (`L211`):** `if (feeAmount != 0)` in `_bridgeNative` is only tested with `feeAmount > 0` (`test_zeroFee_depositsEverything` and `test_dustAmount_owesNoFee` both test `usdc`, not `NATIVE`).
3. **`removeSource` on a `Disabled` source (`L291`):** Transitioning `Active -> Disabled -> Removed` is tested for `AgentOSExecutor` in `AdminTest` (`test_ownerRemovesADisabledSource_forGood`), but `Bridge.t.sol` currently tests `Active -> Removed` only.
4. **Stateful Invariant Campaign:** `test/invariant/Invariants.t.sol` currently targets `AgentOSRouter` + `AgentOSExecutor` only; adding a parallel `BridgeInvariantsTest` asserting zero retained balances, zero lingering allowances, untouched bystander approvals, and exact fee accounting under random `setFee` / `donate` / `bridge` sequences is recommended.

---

### [INFO-05] Cancun EVM Opcode Dependency & `DeployBridge.s.sol` Chain-ID Guard

- **Severity:** Informational
- **Location:** `foundry.toml:14`, `src/AgentOSBridge.sol:9`, `script/DeployBridge.s.sol:51-54`

#### Description
Compiling with `solc 0.8.28` and `evm_version = "cancun"` alongside `ReentrancyGuardTransient` emits EIP-1153 (`TLOAD`, `TSTORE`), EIP-5656 (`MCOPY`), and EIP-3855 (`PUSH0`) opcodes. All three target chains—Base (`8453`), Robinhood Chain (`4663`), and Arbitrum One (`42161`)—natively support Cancun (confirmed by the `19` passing live fork tests). Expanding `AgentOSBridge` at the same deterministic `CREATE2` address (`0xe7b1…bc20`) to future chains requires Cancun opcode support on those chains, the standard `0x4e59…56C` `CREATE2` factory, and adding the verified `RELAY_DEPOSITORY` / `ACROSS_STORE` chain IDs to `DeployBridge.s.sol:51-54` (which changes only the script, preserving `AgentOSBridge`'s `initCodeHash`).

---

## 4. Comprehensive Revert Matrix (Criterion 2 Reference)

Below is the complete catalog of conditions under which `AgentOSBridge.bridge()` (and admin/source functions) will revert atomically:

| # | Category | Condition | Revert Error / Behavior |
|---:|---|---|---|
| 1 | Validation | `block.timestamp > p.deadline` (`block.timestamp == p.deadline` succeeds) | `AgentOSBridge.Expired()` |
| 2 | Validation | `p.amountIn == 0` | `AgentOSBridge.ZeroAmount()` |
| 3 | Validation | `p.orderId == bytes32(0)` | `AgentOSBridge.ZeroOrderId()` |
| 4 | Validation | `p.recipient == address(0)` | `AgentOSBridge.InvalidRecipient()` |
| 5 | Validation | `p.destinationChainId == 0` or `p.destinationChainId == block.chainid` | `AgentOSBridge.InvalidDestination()` |
| 6 | Registry | `p.sourceId` is unregistered (`None`), disabled (`Disabled`), or removed (`Removed`) | `AgentOSBridge.SourceNotActive()` |
| 7 | Arithmetic | `p.amountIn * feeBps > type(uint256).max` (e.g., `p.amountIn == type(uint256).max` when `feeBps > 1`) | `Panic(0x11)` arithmetic overflow |
| 8 | Quote / Fee | `p.amountIn - feeAmount != p.netAmount` (bad caller params, or `owner` changed `feeBps` while tx was in mempool) | `AgentOSBridge.NetAmountMismatch(netAmount, p.netAmount)` |
| 9 | Replay Guard | Same `(msg.sender, p.sourceId, p.orderId)` was already funded via `AgentOSBridge` | `AgentOSBridge.OrderAlreadyFunded()` |
| 10 | Value Check | `p.token == NATIVE` and `msg.value != p.amountIn` | `AgentOSBridge.InvalidValue()` |
| 11 | Value Check | `p.token != NATIVE` and `msg.value != 0` | `AgentOSBridge.InvalidValue()` |
| 12 | State / Pause | Contract is paused by `owner` or `guardian` | `Pausable.EnforcedPause()` |
| 13 | Reentrancy | Token transfer hook, `feeRecipient.receive()`, or rogue source attempts to reenter `bridge()` or `rescue()` | `ReentrancyGuardReentrantCall()` (or `NativeTransferFailed()` when caught inside `feeRecipient.call`) |
| 14 | Native ETH | `p.token == NATIVE`, `feeAmount > 0`, and `feeRecipient` rejects native ETH (or runs out of gas / reverts via EIP-7702 code) | `AgentOSBridge.NativeTransferFailed()` |
| 15 | Native ETH | Direct native ETH transfer sent to `AgentOSBridge` outside `bridge()` | Reverts (no `receive()` or `fallback()`) |
| 16 | Token Quirks | `p.token` is `address(0)` or an EOA (no contract code) | `SafeERC20FailedOperation` / empty staticcall decode revert |
| 17 | Token Quirks | Caller lacks `p.amountIn` balance or `p.amountIn` allowance to `AgentOSBridge` | Token revert or `SafeERC20FailedOperation(token)` |
| 18 | Token Quirks | `p.token` is a fee-on-transfer token taxing `msg.sender -> AgentOSBridge` | `AgentOSBridge.InsufficientInput()` |
| 19 | Token Quirks | `p.token` is a share-based rebasing token (e.g., `stETH`) rounding by `±1–2 wei` on Hop 1 or Hop 2 | `AgentOSBridge.InsufficientInput()` or `AgentOSBridge.DepositIncomplete()` |
| 20 | Token Quirks | `msg.sender` or `feeRecipient` is blacklisted/frozen on `p.token` (e.g., `USDC`, `USDT`, `USDG`), or token is paused | Token blacklist/pause revert |
| 21 | Token Quirks | Token has **both** a non-decrementing ("sticky") allowance **and** reverts on `approve(spender, 0)` | Token revert or `SafeERC20FailedOperation(token)` at `L249` |
| 22 | Source Guard | Registered ERC-20 bridge source pulls `< netAmount` (or reverts internally) | `AgentOSBridge.DepositIncomplete()` (or bubbles source revert) |

---

## 5. Pre-Deployment & Integration Checklist

1. **Gateway (`agentos-dex-api`) Enforcement:**
   - Set `BridgeParams.deadline <= quoteDepositDeadline - safetyBuffer` (**[LOW-01]**).
   - Assert `refundTo == userAddress` (Relay) and `origin.depositor == userAddress` (Across), never `address(AgentOSBridge)` (**[INFO-01]**).
   - Never reuse an `orderId` across wallets; check `AcrossStore.storedFunding(orderId, token) == 0` when simulating `"across"` quotes (**[LOW-03]**).
   - Filter out fee-on-transfer and share-based rebasing tokens (`stETH`, etc.) (**[LOW-05]**).
2. **Deployment & Governance (`DeployBridge.s.sol`):**
   - Broadcast `DeployBridge.s.sol` across Base (`8453`), Robinhood Chain (`4663`), and Arbitrum One (`42161`) with identical `(owner, feeRecipient, feeBps)` so all three land on `0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20`.
   - Immediately execute `transferOwnership(safe)` -> `acceptOwnership()` on all three chains, configure a `guardian` hot key (`setGuardian`), and ensure `feeRecipient` is a dedicated address without restrictive EIP-7702 code (**[LOW-04]**).
3. **Indexer Hygiene:**
   - Never credit `Bridged` events without verifying token allowlists and matching `orderId` against Relay/Across status APIs (**[INFO-02]**).
