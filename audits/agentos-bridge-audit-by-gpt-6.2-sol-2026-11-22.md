# AgentOSBridge — Security Audit

**Reviewer:** GPT-6.2 Sol  
**Date:** 2026-11-22  
**Revision reviewed:** `add7cae` (`main`)  
**Contract:** [`src/AgentOSBridge.sol`](../src/AgentOSBridge.sol)  
**Status:** Not deployed according to the repository README at the time of review

## Executive summary

Under the stated assumptions that **Across Protocol**, **Relay**,
`agentos-dex-api`, and `agentos-dex-frontend` are trusted, I found **no critical
or high-severity contract vulnerability** in `AgentOSBridge.sol`.

The contract correctly limits normal ERC-20 collection to the immediate caller,
uses a temporary allowance bounded by the net deposit, protects external calls
with `nonReentrant`, and atomically rolls back the order marker and transfers if
the transaction reverts. The owner/guardian separation also prevents the
guardian from changing sources, fees, rescue destinations, or ownership.

The contract is **not a self-authenticating bridge-order authorization layer**.
`token`, `orderId`, `destinationChainId`, `recipient`, and most order terms are
caller-supplied. The contract can fund an order but cannot inspect the other
chain or prove that the order pays the displayed recipient. This is acceptable
only if the trusted API/frontend preserve the exact quote and the integration
uses a strict supported-token policy.

### Findings summary

| ID | Severity | Title | Status |
| --- | --- | --- | --- |
| M-01 | Medium — integration/token support | Source-side transfer-tax or rebasing behavior can make the source receive less than `netAmount` while the transaction succeeds | Open |
| M-02 | Medium — integration/refund handling | Order terms and refund routing are not authenticated on-chain | Open |
| L-01 | Low | Extreme `amountIn` can overflow the fee multiplication and revert | Open |
| L-02 | Low — operational | Failed or refunded orders have no user claim mechanism in this contract | By design; release gate |
| I-01 | Informational | Duplicate protection is per caller, not global | Intentional; monitor source semantics |
| I-02 | Informational | `Bridged` is not proof of destination delivery | Documented |

No public path was found for a third party to drain another user's standing
ERC-20 approval through the Bridge, or to spend a pre-existing Bridge balance
in a normal standard-token deposit.

## 1. Scope and trust model

### In scope

- `src/AgentOSBridge.sol`;
- `script/DeployBridge.s.sol`;
- `test/unit/Bridge.t.sol`;
- `test/fork/BridgeFork.t.sol`;
- `test/mocks/MockBridges.sol` and `test/mocks/MockTokens.sol`;
- the Bridge section of `README.md`; and
- the pinned OpenZeppelin implementations used by the contract.

### Assumptions

1. Relay's registered Depository is the intended implementation and is trusted
   to account for deposits, settlement, and refunds.
2. Across's registered `store` contract is the intended implementation and is
   trusted to account for prefunding, settlement, and refunds.
3. `agentos-dex-api` produces valid, fresh quotes and does not substitute an
   order for a different user, token, amount, destination, or refund address.
4. `agentos-dex-frontend` displays important quote fields and does not ask the
   user to sign inconsistent parameters.
5. The owner/Safe and fee recipient are trusted governance components.
6. Only standard, supported ERC-20 tokens are exposed to users unless the
   nonstandard-token risks in this report are explicitly accepted.

Trusting the API/frontend does not remove the public-contract boundary: any
caller can invoke `bridge` directly with arbitrary `BridgeParams`. The contract
does not verify an API signature or a quote commitment.

## 2. Security properties that held

### 2.1 User input isolation

ERC-20 collection always uses `msg.sender`:

```solidity
token.safeTransferFrom(msg.sender, feeRecipient, feeAmount);
token.safeTransferFrom(msg.sender, address(this), netAmount);
```

There is no caller-controlled `from` address. A stranger cannot submit
`BridgeParams` that makes the Bridge pull from another account's approval.

### 2.2 Bounded and temporary source allowance

The Bridge approves only `netAmount` to the registered source target. For the
registered Relay and Across call shapes, this bounds the source's normal
`transferFrom` pull. The post-call check and conditional approval reset prevent
an ordinary source from leaving a residual allowance.

This conclusion assumes standard ERC-20 allowance semantics. A malicious token
that lies about allowance or transfer behavior must not be supported.

### 2.3 Stray balances are isolated

The `held` snapshot is taken before the Bridge pulls the caller's net amount.
The caller's transfer must increase the Bridge balance by at least `netAmount`,
and the source must return the Bridge to exactly `held`. A pre-existing token
balance cannot subsidize another caller's deposit.

### 2.4 Reentrancy and rollback

`bridge` and `rescue` use OpenZeppelin `ReentrancyGuardTransient`. This covers
callbacks from the fee recipient, token calls, and Relay/Across calls. A normal
native transfer cannot be sent into the Bridge because it has no payable
fallback/`receive` function.

If a later call reverts, the EVM rolls back the fee transfer, user transfer,
source approval, source-side deposit, and `_funded` marker. The user still pays
gas, and an approval granted in an earlier transaction remains until revoked.

`ReentrancyGuardTransient` requires EIP-1153/Cancun support. Every deployment
chain must be checked for this capability.

### 2.5 Administrative boundaries

- Only the owner can add, enable, remove, or reconfigure a source.
- Source IDs are write-once; removed IDs cannot be reused.
- The guardian can only pause the bridge and disable an active source.
- Only the owner can unpause, enable, remove, change fees, change the fee
  recipient, rescue, or change the guardian.
- Fee BPS is capped at 100 (1%).
- Ownership is two-step and renunciation is disabled.

These properties are covered by the unit tests. They do not protect against a
compromised owner/Safe, which is outside the stated trust model.

## 3. Findings

### M-01 — Source-side token behavior can underfund the bridge order

**Severity:** Medium — integration/token support  
**Status:** Open  
**Location:** `src/AgentOSBridge.sol:223-249`

#### Description

The Bridge measures only the transfer from the user into itself:

```solidity
uint256 held = token.balanceOf(address(this));
token.safeTransferFrom(msg.sender, address(this), netAmount);
if (token.balanceOf(address(this)) - held < netAmount) revert InsufficientInput();
```

It does not measure the source's token balance before and after the source call.
Therefore a token that taxes, burns, rebases, or otherwise credits the source
with less than `netAmount` can produce this successful sequence:

1. The user-to-Bridge transfer credits the full requested net amount.
2. The Bridge approves `netAmount` and the source pulls it.
3. The token credits the source with less than `netAmount`.
4. The Bridge balance returns to `held`, so `DepositIncomplete` is not raised.

The source can consequently record/process a deposit whose actual token balance
is less than the quoted amount, or the order can later fail/refund under source
rules. The Bridge cannot recover a token-side loss.

This is different from a tax on the user-to-Bridge transfer, which is measured
and reverts when the Bridge receives less than `netAmount`.

#### Impact

A transaction can succeed while the source receives less than
`Bridged.netAmount`, causing loss of value or failed/mis-sized cross-chain
delivery. A malicious token could make the behavior arbitrary, although such a
token is outside the trusted-token assumption.

#### Recommendation

Use a per-chain allowlist of standard tokens whose transfer behavior is verified.
Reject transfer-tax and rebasing tokens unless separately supported. If arbitrary
tokens must be accepted, snapshot the source balance before and after the source
call and require the expected increase, subject to the limitations of tokens
with unreliable `balanceOf` or asynchronous rebases.

#### Test gap

`test_revert_feeOnTransferToken` tests a tax on the user-to-Bridge transfer. It
does not test a token that taxes only the Bridge-to-source transfer. The README
already documents this limitation.

---

### M-02 — Order terms and refund routing are not authenticated on-chain

**Severity:** Medium — integration/refund handling  
**Status:** Open  
**Location:** `src/AgentOSBridge.sol:73-90`, `162-205`

#### Description

The Bridge validates only basic shape and the local fee equation. In particular:

- `recipient` is checked for nonzero but is never passed to Relay or Across;
- `destinationChainId` is emitted but never acted upon;
- `token` selects native versus ERC-20 handling but is not checked against the
  source's quoted token;
- `orderId` is forwarded without a quote signature or on-chain lookup; and
- `netAmount` is locally recomputed, but is not proven to match the source order's
  token, destination, recipient, or refund terms.

The contract comments correctly state that it cannot see the other chain. A
stale, mismatched, or maliciously constructed parameter set can therefore fund
a different order than the user believes. The impact can be the full net deposit
because this contract has no destination minimum or source-side order
verification.

Refunds are a critical boundary. Relay's explicit deposit carries a `depositor`
argument and the Bridge sets it to `msg.sender`. Across's `store` call has no
depositor argument; its refund behavior depends on Across's prefunded-store
semantics and the order's off-chain record. A source-event comparison does not
prove that a real quoted order fills or refunds to the intended user.

If a source refunds to the Bridge, the only recovery path here is owner-only
`rescue`; there is no per-user claim ledger. If the source expects a user
depositor while the Bridge is the actual funder, the order may fail to match.
These cases must be tested with real API-generated orders.

#### Recommendation

Before asking the user to sign, the API/frontend should:

1. bind chain ID, Bridge address, source ID, token, gross amount, fee BPS, net
   amount, order ID, destination chain, recipient, refund address, source target,
   and expiry to one quote object;
2. decode the transaction and require exact equality with that object;
3. simulate the exact calldata from the actual user with the exact `msg.value`;
4. execute controlled Relay and Across quotes, including a failure/refund case,
   and verify that the user receives the refund; and
5. reconcile source/API terminal status before reporting completion.

For a future version, consider an on-chain signed quote commitment over these
fields, including `block.chainid` and the Bridge address.

#### Test gap

`test/fork/BridgeFork.t.sol` fetches no quote and explicitly does not prove that
a real order is filled or refunded correctly.

---

### L-01 — Extreme `amountIn` can overflow fee calculation

**Severity:** Low  
**Status:** Open  
**Location:** `src/AgentOSBridge.sol:174`

```solidity
uint256 feeAmount = (p.amountIn * feeBps) / BPS_DENOMINATOR;
```

For any nonzero fee, an `amountIn` greater than
`type(uint256).max / feeBps` causes Solidity panic `0x11`. At 100 bps this is
approximately `2^256 / 100`, far beyond any practical token/native balance, so
this is not a practical theft or protocol-wide DoS vector. It is nevertheless an
avoidable user-triggerable revert for malformed extreme input.

Use overflow-safe `mulDiv` arithmetic, split the calculation into quotient and
remainder terms, or reject amounts above an explicit supported maximum before
multiplication. Preserve the current floor-rounding semantics.

### L-02 — Failed or refunded orders have no user claim path in this contract

**Severity:** Low — operational  
**Status:** By design; release gate  
**Locations:** `src/AgentOSBridge.sol:337-349`, source-specific settlement

The Bridge is atomic only until the source call returns. It cannot enforce that a
source later fills an order or observe a destination-chain refund. If a refund is
sent to the Bridge, the owner must identify it and call `rescue`; there is no
user-specific accounting or automatic claim path.

This is not a public unauthorized withdrawal because `rescue` is owner-only. It
is an operational dependency that can become a user-support or loss event if
quote refund routing is wrong.

Before production, define a source/API refund runbook, monitor unexpected Bridge
balances, and ensure refunds are quoted to the user wherever the source permits.

### I-01 — Duplicate protection is per caller, not global

**Severity:** Informational  
**Status:** Intentional; monitor source semantics  
**Location:** `src/AgentOSBridge.sol:103-105`, `181-186`

The funded marker is keyed by `(sender, sourceId, orderId)`. This intentionally
prevents a stranger from consuming another user's marker, but it permits two
different callers to submit the same order ID. For Relay, the explicit depositor
separates the deposits. Across's `store` has no depositor argument and live
prefunding semantics can aggregate funding by witness/token.

This is not a direct drain of the victim's funds: the second caller supplies its
own funds. It can still confuse reconciliation or source-specific order handling.
Monitor duplicate source-side funding and do not use a global marker without
considering front-running denial of service.

### I-02 — `Bridged` is not proof of destination delivery

**Severity:** Informational  
**Status:** Documented

Any caller can emit an apparently valid event using a token and order ID of its
choice. `recipient` and `destinationChainId` are event metadata only. Indexers
must reconcile the event with the approved token list, source configuration,
trusted source/API order data, and terminal source status.

## 4. Revert conditions

| Condition | Result |
| --- | --- |
| `block.timestamp > deadline` | `Expired()` |
| zero amount/order/recipient | `ZeroAmount`, `ZeroOrderId`, or `InvalidRecipient` |
| zero/current destination chain | `InvalidDestination()` |
| inactive or unknown source | `SourceNotActive()` |
| net amount differs from current fee | `NetAmountMismatch()` |
| native value mismatch or ERC-20 with value | `InvalidValue()` |
| user-to-Bridge transfer is taxed below net | `InsufficientInput()` |
| source takes less and leaves Bridge short | `DepositIncomplete()` |
| fee recipient rejects native coin | `NativeTransferFailed()` |
| token/source rejects a call | bubbled token/source or `SafeERC20` error |
| callback re-enters `bridge`/`rescue` | `ReentrancyGuardReentrantCall()` |
| extreme fee multiplication | Solidity panic `0x11` |

Same-transaction failures roll back the fee, user transfer, approval, source
deposit, and order marker. They do not roll back gas or an approval from an
earlier transaction.

## 5. Overflow/underflow assessment

- `p.amountIn * feeBps` can overflow for an extreme amount and nonzero fee
  (L-01); it reverts rather than wraps.
- `p.amountIn - feeAmount` is safe for the nonzero amount and `feeBps <= 100`
  once fee multiplication completes.
- `balanceOf(address(this)) - held` can underflow if a rebasing/callback token
  decreases the Bridge balance between reads; that reverts and rolls back the
  transaction rather than creating a drain.
- The final Bridge balance uses equality, so an extra source-side credit causes a
  revert rather than an arithmetic payout.
- No counter or mapping arithmetic wrap was identified.

No exploitable arithmetic path was found that converts overflow into a fee bypass,
over-approval, source drain, or user balance increase.

## 6. Attack-surface answers

### Can a third party spend another user's approval?

Not through the normal `bridge` path. Both user transfers use `msg.sender` as the
approval owner. The source allowance belongs to the Bridge and is bounded to the
current net deposit.

### Can a third party drain a stray Bridge balance?

Not through `bridge`. The `held` snapshot isolates pre-existing balances. The
owner can intentionally rescue stray funds; that is an administrative trust
decision, not a public exploit.

### Can a malicious caller steal through another user's order ID?

No direct theft path was identified. The malicious caller supplies its own funds.
The caller can cause duplicate or confusing source-side accounting, especially
for Across, but cannot pull the victim's tokens through this contract.

### Can the contract guarantee the displayed recipient receives the bridge funds?

No. `recipient` is never passed to either source. The source/API order determines
the actual destination.

### Can a successful transaction still lead to a user loss?

Yes, if an unsupported token underfunds the source order, if the wrong/stale order
is supplied, if source refund routing is wrong, or if a source later fails. For
allowlisted standard tokens and an intact trusted quote pipeline, no such loss
path was demonstrated in this source review.

## 7. Evidence and test coverage

Commands run:

```sh
forge build
forge test --offline --no-match-path 'test/fork/*' --summary
```

Results:

- `forge build`: passed; existing lint warnings were reported.
- `BridgeTest`: **50 passed, 0 failed**.
- `AdminTest`: **43 passed, 0 failed**.
- `RouterSwapTest`: **34 passed, 0 failed**.
- `InvariantsTest`: **7 passed, 0 failed**; 128 runs at depth 64.
- Default offline total: **134 tests passed, 0 failed**, plus 7 invariant
  properties passed.

The Bridge fork suite exists for Base, Robinhood Chain, and Arbitrum One, but its
live cases were not executed in the offline run. They compare direct and wrapped
source calls/events; they do not consume real API quotes, wait for destination
fills, or test real refunds.

Important missing tests before deployment:

1. a token taxed only on the Bridge-to-source transfer;
2. a rebasing token changing the Bridge balance between reads;
3. amounts near the fee multiplication overflow threshold;
4. API-generated Relay fill and refund cases;
5. API-generated Across `prefunded-store` fill and refund cases;
6. refund behavior when the funding transaction sender is the Bridge;
7. duplicate Across prefunding by different callers; and
8. every production token/source/chain combination.

## 8. Release gates and recommendations

Before production enablement:

1. Publish a per-chain allowlist of standard, tested tokens and reject transfer-tax,
   rebasing, and unusual-approval tokens unless separately verified.
2. Bind and display source, token, gross amount, fee, net amount, order ID,
   destination, recipient, refund address, Bridge address, and expiry.
3. Decode and simulate the exact transaction from the actual user with exact
   `msg.value` before requesting approval/signature.
4. Execute controlled real Relay and Across quotes, including failure/refund
   cases, and verify user-side refund receipt.
5. Reconcile `Bridged` events with source/API terminal status and monitor
   unexpected Bridge balances, duplicate witnesses, and refund-to-Bridge events.
6. Verify EIP-1153 support on every deployment chain.

For the next contract revision, use overflow-safe fee arithmetic, consider
source-specific receipt accounting or strict token validation, and consider an
on-chain signed quote commitment if the contract must independently authenticate
destination/order terms.

## Bottom line

Under the stated trust assumptions and with a strict supported-token policy, the
core custody, approval isolation, and reentrancy design is sound. No
critical/high-severity public drain or reentrancy issue was found, and no
exploitable overflow that steals funds was found.

Production sign-off should remain conditional on API/frontend quote binding, a
real Relay/Across refund test, and a verified token allowlist. The contract should
not be presented as proof that the displayed destination or recipient received
funds; that requires source/API reconciliation.
