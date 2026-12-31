# agent-os-dex-contracts

The on-chain layer of the AgentOS DEX gateway: users call **AgentOSRouter**,
the Router takes the AgentOS fee in the sell token, and **AgentOSExecutor**
runs an aggregator's calldata (0x first; more can be added without a
redeploy). **AgentOSBridge** does the same for bridging, as a separate
contract.

The AgentOS DEX gateway quotes the aggregators with the Executor as taker and
recipient, and hands users a transaction that calls the Router. This README
covers what you need to work on the contracts themselves.

**Deployed on Base, Robinhood Chain and Arbitrum One. No formal third-party
audit.** The reports in [`audits/`](audits/README.md) are reviews written by AI
models. To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Deployments

The Router, Executor and wrap adapter were deployed with `script/Deploy.s.sol`,
on Base and Robinhood Chain on 2026-11-18 and on Arbitrum One on 2026-11-22. The
Bridge was deployed with `script/DeployBridge.s.sol` on all three chains on
2026-11-22. Every contract is verified on Etherscan. The Router, Executor and
Bridge each sit at the same address on every chain.

| Contract | Base (8453) | Robinhood Chain (4663) | Arbitrum One (42161) |
|---|---|---|---|
| `AgentOSRouter` (`AGGREGATOR_ROUTER`) | [`0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c`](https://basescan.org/address/0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c) | [`0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c`](https://robin.etherscan.io/address/0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c) | [`0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c`](https://arbiscan.io/address/0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c) |
| `AgentOSExecutor` (`AGGREGATOR_EXECUTOR`) | [`0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6`](https://basescan.org/address/0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6) | [`0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6`](https://robin.etherscan.io/address/0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6) | [`0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6`](https://arbiscan.io/address/0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6) |
| `AgentOSWrapAdapter` | [`0x46b4f62A68F2Ee289215735F19d4f0e09802Cf66`](https://basescan.org/address/0x46b4f62A68F2Ee289215735F19d4f0e09802Cf66) | [`0x4695326b3B2012b0BBF50843D97F1D5A325A912d`](https://robin.etherscan.io/address/0x4695326b3B2012b0BBF50843D97F1D5A325A912d) | [`0xf11543B7EE487FC13327cBE7a4bA0b7204Af26fE`](https://arbiscan.io/address/0xf11543B7EE487FC13327cBE7a4bA0b7204Af26fE) |
| `AgentOSBridge` (`AGGREGATOR_BRIDGE`) | [`0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20`](https://basescan.org/address/0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20) | [`0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20`](https://robin.etherscan.io/address/0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20) | [`0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20`](https://arbiscan.io/address/0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20) |

Configuration, the same on every chain:

| Setting | Value |
|---|---|
| Owner | Safe `0xA14c94Ff5dd3C5c645c9c32c12b512C17579334D` (2 of 3) |
| Fee recipient | `0xdB79578522d2397341954831911b71712136282c` |
| Fee | Router 20 bps, Bridge 5 bps |
| Guardian | not set, on the Router or the Bridge |
| Router sources | `0x` → AllowanceHolder `0x0000000000001fF3684f28c67538d4D072C22734`; `wrap` → that chain's `AgentOSWrapAdapter`; `uniswap` and `uniswap-native`, added 2026-11-20 (see [Uniswap](#uniswap)); `okx`, added 2026-11-22 (see [OKX](#okx)). On Arbitrum One all five were registered on 2026-11-22 |
| Bridge sources | `relay` and `across`, registered at deploy; `across-v5` is not registered yet (see [Bridge](#bridge)) |

The constructor arguments the CREATE2 addresses are built from were the
deployer `0x335d21a7627Ee4752E66F9b8f7BD49be102C82d8` as initial owner, the fee
recipient above and 20 bps (5 bps for the Bridge). A redeploy with other values
lands elsewhere.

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

Registered by the Safe on Base and Robinhood Chain on 2026-11-20, and on
Arbitrum One on 2026-11-22. The Uniswap Trading API,
asked for its approve-then-swap flow (`x-permit2-disabled: true`), answers
with one of two entry points, so Uniswap is two sources:

| Source id | `callTo` | `approveTo` | Selector | Used for |
|---|---|---|---|---|
| `uniswap` | SwapProxy `0x02E5be68D46DAc0B524905bfF209cf47EE6dB2a9` | the same | `0x2894adf9` `execute(address,address,uint256,bytes,bytes[],uint256)` | selling an ERC-20 |
| `uniswap-native` | that chain's Universal Router | none (`address(0)`) | `0x3593564c` `execute(bytes,bytes[],uint256)` | selling the native coin |

SwapProxy is at the same address on every chain. The Universal Router is not:
`0xd6145b2D3F379919E8CdEda7B97e37c4b2Ca9c40` on Base,
`0x204FAca1764B154221e35c0d20aBb3c525710498` on Robinhood Chain,
`0x2d01411773c8C24805306E89A41F7855C3c4Fe65` on Arbitrum One (what the Trading
API named as `swap.to` of a native sell on 2026-11-22, registered by the Safe
the same day).

Against the two rules above: Uniswap writes the swapper's address into the
calldata as the recipient on both entry points, so a replay pays the Executor;
SwapProxy takes its caller's tokens with `transferFrom` and has no other
function; and the Universal Router can take a caller's tokens only through
Permit2, which the Executor never approves and cannot sign for.
`test/fork/UniswapFork.t.sol` runs each of these against the live contracts.

`script/safe/add-uniswap-sources.*.json` is the Safe Transaction Builder batch
that registered both sources on each chain.

### OKX

Registered by the Safe on all three chains on 2026-11-22, with
`script/safe/add-okx-source.*.json` (the Safe Transaction Builder batch for
each chain; on Robinhood Chain in
`0xf69d67560c6b92053eb9890bf92a0960249af8a2a853a304658587d8a7e9f272`). Read
back from `Executor.getSource("okx")` on all three: active, `dagSwapTo` allowed,
`dagSwapByOrderId` not. OKX is one source per chain:

| Source id | `callTo` | `approveTo` | Selector |
|---|---|---|---|
| `okx` | that chain's OKX DexRouter | that chain's OKX TokenApprove | `0x0c307f76` `dagSwapTo(uint256,address,(uint256,address,uint256,uint256,uint256),(address[],address[],uint256[],bytes[],uint256)[])` |

| | Base (8453) | Robinhood Chain (4663) | Arbitrum One (42161) |
|---|---|---|---|
| DexRouter | `0x67d03631FE51B741C0C00c4E16eb662AC84381df` | `0x6e2A35A7AD683cF634D91492d73bb7FF774c6919` | `0x09f94b5Fc68e227C323A6FbaE3Bd98C97fD8c849` |
| TokenApprove | `0x57df6092665eb6058DE53939612413ff4B09114E` | `0x42170295F1173c9e5874ea9d00c6d137E1a4f53d` | `0x70cBb871E8f30Fc8Ce23609E9E0Ea87B6b222F58` |

All are what OKX's API named on 2026-11-22: the router is `tx.to` of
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

OKX's router has other entry points, and the API picks one per route. On
Arbitrum One it was seen answering a single-pool swap with `uniswapV3SwapTo`
(`0x0d5f0e3b`) instead of `dagSwapTo`. That selector is not registered on any
chain: the gateway does not wrap such an answer, and the swap is served by
another source.

The DexRouter is not a proxy: a new OKX router is a new address. When OKX
replaces one, its API starts naming the new address, the gateway stops
wrapping OKX answers on that chain (it checks `tx.to` against the router
registered here), and the new router is registered under a new id, since
`okx` can never be edited. OKX has announced a security upgrade of its EVM
routers; whether it moves these addresses is not known yet.

## Bridge

`src/AgentOSBridge.sol` is the same idea for bridging: users approve and call
it, it takes the AgentOS fee out of the token and deposits the rest into a
bridge on the caller's behalf. It is a separate contract from the Router and
shares no state with it. It is live on all three chains (see
[Deployments](#deployments)) and, like the Router, has had no formal third-party
audit.

| Source id | Status on-chain | Bridge contract (same address on all three chains) | Call the Bridge makes |
|---|---|---|---|
| `relay` | active | Relay Depository `0x4cD00E387622C35bDDB9b4c962C136462338BC31` | `depositErc20(msg.sender, token, net, orderId)` or `depositNative{value: net}(msg.sender, orderId)` |
| `across` | active, to be disabled by the batch below | Across `PrefundedAdapter` `0x794dBdbDBFd3f8A3b887F4513bf5FF29edD04a94`, since replaced by Across | the same as `across-v5` |
| `across-v5` | **not registered yet** | Across V5 `PrefundedAdapter` `0xC3C54DEB984E847949CB0400e0baDA8103e1F069` | `store(orderId, token, net)` or `store{value: net}(orderId, address(0), 0)` |

The status column was read from all three chains on 2026-12-31.

The Depository is the deposit target of Relay's `POST /quote/v2` asked with
`explicitDeposit: true`, as named on 2026-11-22. The V5 `PrefundedAdapter` is the
target of the `prefunded-store` transaction of Across's `POST /v1/quotes`, as
listed at docs.across.to/introduction/contracts on 2026-12-30.

Across redeploys that contract and says so in its docs, and a source id is
written once, so a new address is a new id. The Bridge was deployed with
`across` pointing at `0x794dBdbDBFd3f8A3b887F4513bf5FF29edD04a94`, which Across
has since replaced. Both are verified `PrefundedAdapter`s bound to the same
Across Gateway (`0x998d7c178A1F9607b47eA3A8e22426451b3ce707`), and `store` has the
same signature on both, so the Bridge itself does not change.
`script/safe/switch-across-to-v5.*.json` is the Safe Transaction Builder batch
for each chain that registers `across-v5` and disables `across`. **None of the
three has been executed yet**, and the gateway must not encode `across-v5` before
all of them have been. To read it back once they have (expect the V5 address,
`2`, `1`; and status `3` for `across`):

```bash
for id in across-v5 across; do
  cast call 0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20 "getSource(bytes32)(address,uint8,uint8)" \
    $(cast format-bytes32-string $id) --rpc-url $RPC_URL_8453
done
```

How it differs from the Router:

- **It forwards no calldata.** A source is a bridge contract plus one of the
  two call shapes above (`SourceKind`), and the Bridge writes the call itself.
  The caller chooses the token, the amount and the order id; the depositor is
  always `msg.sender` and the deposit is always the amount less the fee. There
  is no Executor because there is nothing foreign to run. The price is that a
  bridge with another entry point needs a new version of this contract.
- **It cannot check the outcome.** The Router reverts unless the recipient
  received `minAmountOut`. The Bridge cannot see the other chain: who is paid
  what, and where, is fixed by the order the bridge quoted off-chain under
  `orderId`. `destinationChainId` and `recipient` are emitted for whoever
  indexes `Bridged` and are never acted on.
- **`netAmount` binds the call to the quote.** The gateway quotes the bridge
  for `amountIn` less the fee. If `feeBps` changed between the quote and the
  call, the Bridge reverts with `NetAmountMismatch` rather than fund the order
  with a different amount.
- **One deposit per order.** The Bridge remembers which order ids each
  caller has funded on each source and reverts with `OrderAlreadyFunded` on a
  second deposit, so a caller retrying a transaction it thought was lost does
  not pay twice. Across's escrow adds a repeat deposit to the same order and
  records no depositor, so a duplicate there would have nothing on-chain
  saying whose it is. The mark is per caller: a stranger cannot use up an id
  that is someone else's to fund.
- **`Bridged` is not proof of a bridge.** Every field in it is the caller's
  choice, the token included, and anyone can emit one for a token they
  deployed under any order id. An indexer should count it only for tokens it
  knows, and only against the bridge's own record of that order.
- **Tokens that take a cut of their own transfers are not supported.** One
  that taxes the hop from the caller is refused (`InsufficientInput`). One that
  taxes only the hop from the Bridge to the bridge contract is not noticed, and
  the order is funded short.
- **Refunds go where the order says, not to the Bridge.** Both bridges refund
  the address written into the order when it was quoted. The gateway must
  always quote with the user as that address (`refundTo` on Relay,
  `origin.depositor` on Across): an order quoted with the Bridge as depositor
  would refund into a contract that can only be emptied by `rescue`.

Same fee cap (100 bps), same guardian and pause rules, same write-once source
ids as the Router and Executor. The fee is 5 bps by default.

`test/unit/Bridge.t.sol` (53 tests) runs it against mocks, including sources
that take less than the deposit, fail, re-enter or send the coin back, and
tokens and fee recipients that re-enter.
`test/invariant/BridgeInvariants.t.sol` (8 invariants) drives deposits of every
token shape into both sources, retries of an order already funded, donations
to the Bridge and fee changes, and holds that the Bridge keeps nothing but
what was donated to it, leaves no allowance, never touches a bystander's
approval, and hands the fee recipient and each source exactly what it should.
`test/fork/BridgeFork.t.sol` (21 tests, 7 per chain) runs it against the live
Depository and escrow: each case makes the same deposit directly and through
the Bridge and requires the bridge contract's own events to match byte for
byte, since those events are all Relay and Across have to match a deposit to an
order. It fetches no quote and needs no API key. What no fork test can show is
that a real order funded this way is filled; that needs a real transfer.

### Deploying the Bridge

The same steps as the Router (see [Deploying](#deploying)), with
`script/DeployBridge.s.sol`:

```bash
AGGREGATOR_OWNER=<deployer EOA> AGGREGATOR_FEE_RECIPIENT=<address> \
  forge script script/DeployBridge.s.sol --rpc-url <rpc> --sender <deployer EOA>
```

`BRIDGE_FEE_BPS` is optional and defaults to 5. With the deployer
`0x335d21a7627Ee4752E66F9b8f7BD49be102C82d8`, the fee recipient
`0xdB79578522d2397341954831911b71712136282c` and 5 bps, it lands on
`0xe7b13ae215b1aa7b5F42ac0cAFAffdD54441bc20`, the live address, on all three
chains. That address is a hash of the bytecode, so it changes with any change to
`AgentOSBridge.sol` or to `foundry.toml`.

Add `--broadcast --account <keystore>` to send. The script deploys the Bridge
and registers `relay` and `across-v5`; it refuses any chain other than the three
above, where the source addresses were not checked. Then verify
(`src/AgentOSBridge.sol:AgentOSBridge`, constructor arguments
`f(address,address,uint16)`), hand ownership to the Safe, and set
`AGGREGATOR_BRIDGE` on the gateway.

## Working on it

Requires Foundry **1.5.1 or newer**: the fork tests execute the live 0x
Settler, which uses Osaka opcodes that older releases cannot run.

```bash
git submodule update --init --recursive
forge build
forge test
```

`forge test` runs 130 unit tests and 15 invariants and needs no network. The 85
fork tests skip unless an RPC is given:

```bash
FOUNDRY_PROFILE=fork \
  FORK_RPC_8453=https://mainnet.base.org \
  FORK_RPC_4663=https://rpc.mainnet.chain.robinhood.com \
  FORK_RPC_42161=https://arb1.arbitrum.io/rpc \
  UNISWAP_API_KEY=<key> \
  OKX_API_KEY=<key> OKX_API_SECRET=<secret> OKX_API_PASSPHRASE=<passphrase> \
  forge test --match-path 'test/fork/*'
```

They swap through the contracts on a fork of each chain with a quote fetched
live for every swap. The `fork` profile turns on `ffi` for the three scripts
that fetch them; the default profile never runs a subprocess.

- `test/fork/ZeroExFork.t.sol` (21 tests) quotes 0x with `test/fork/quote.sh`
  — from 0x directly when `ZEROX_API_KEY` is set, otherwise through the public
  gateway.
- `test/fork/UniswapFork.t.sol` (22 tests) quotes the Uniswap Trading API with
  `test/fork/uniswap-quote.sh` and skips without `UNISWAP_API_KEY`. It
  registers Uniswap the way it has to be registered on-chain, as two sources
  (see [Uniswap](#uniswap)), and on Robinhood Chain also buys and sells a
  stock token, which 0x does not trade.
- `test/fork/OkxFork.t.sol` (21 tests) asks the OKX DEX API for a swap with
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
   (Etherscan API v2) covers every chain here.

   On Base and Arbitrum One, adding
   `--verify --etherscan-api-key $ETHERSCAN_API_KEY` to the broadcast verifies
   everything in the same run.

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

Chains wired into the script: Base (8453), Robinhood Chain (4663) and Arbitrum
One (42161). All three have 0x AllowanceHolder at
`0x0000000000001fF3684f28c67538d4D072C22734` and the deterministic CREATE2
deployer at `0x4e59b44847b379578588920cA78FbF26c0B4956C`.

### Arbitrum One (42161)

Deployed 2026-11-22, the same five steps as above:

| Step | Transaction |
|---|---|
| Router and Executor (block 526461217) | `0xcf05fb8c13b16b0de2d3fa6dad3829864d9777e594101df18740bb1ce426e91e` |
| `0x` source | `0x28b8d23fdf715188495a0954d008941e1e5c5a4890cec6bad0a9e0a445a04990` |
| Wrap adapter | `0xf3c4cdaa3f556d4c640ea675585cfcdbe92b76007d1f48e77b1f24eac65e4bdf` |
| `wrap` source | `0x1431861d10d18f23c0c4f10cdc40ce0069cafb67ec164fe8475a1f2726593f47` |
| `transferOwnership` to the Safe | `0x7090916050168017207ed6b7d3ddeea62fa23a4e115c4d5167c0aa9c10790de0` |

The Safe then called `acceptOwnership()` on the Router and ran the two
Transaction Builder batches kept in `script/safe/`:
`add-uniswap-sources.arbitrum.42161.json` and
`add-okx-source.arbitrum.42161.json`.

Read back the same day: the owner is the Safe, no owner is pending, all five
sources are active with exactly the selectors listed above, and a 1 ETH to USDC
swap simulated through the live Router with a live quote returned the quoted
amount through both `uniswap-native` and `okx`.

To read it back again:

```bash
cast call 0x4Cf93bac8920b1EFc92B0d2C84dcbE56802E530c "owner()(address)" --rpc-url $RPC_URL_42161
for id in 0x wrap uniswap uniswap-native okx; do
  cast call 0x5118B3959192a6f79B05c8b2A50b58B0DA192FA6 "getSource(bytes32)(address,address,uint8)" \
    $(cast format-bytes32-string $id) --rpc-url $RPC_URL_42161
done
```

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
