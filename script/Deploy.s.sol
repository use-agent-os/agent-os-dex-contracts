// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgentOSRouter} from "../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../src/AgentOSExecutor.sol";
import {AgentOSWrapAdapter} from "../src/AgentOSWrapAdapter.sol";

/// Deploys the Router (which deploys its Executor), the wrap adapter, and
/// registers the two sources the gateway uses.
///
/// The Router goes through the deterministic CREATE2 deployer, so its address
/// depends only on the salt, the bytecode and the constructor arguments. Run
/// this with the SAME three values on every chain and the Router and Executor
/// land on the same pair of addresses everywhere — which is what lets the
/// gateway carry one `AGGREGATOR_ROUTER` / `AGGREGATOR_EXECUTOR` for all chains.
///
/// Environment:
///   AGGREGATOR_OWNER          initial owner. Must be the broadcasting account,
///                             because registering sources is owner-only. Hand
///                             ownership to a Safe afterwards (two-step).
///   AGGREGATOR_FEE_RECIPIENT  where fees are sent.
///   AGGREGATOR_FEE_BPS        optional, default 20. At most 100.
///
/// Safe to run again. Each step is skipped when its result is already on
/// chain, so a run that stopped half way — or found that someone else had
/// already deployed the same bytecode with the same salt, which anyone can do —
/// picks up where things stand. A CREATE2 address is a hash of the code and
/// its constructor arguments, so a contract found there is the one this script
/// would have deployed.
///
/// Dry run (prints the addresses, sends nothing):
///   forge script script/Deploy.s.sol --rpc-url <rpc> --sender $AGGREGATOR_OWNER
/// For real, add: --broadcast --account <keystore name>
contract Deploy is Script {
    /// Change this and every address changes. Bump it for a new deployment of
    /// changed code rather than reusing it.
    bytes32 internal constant SALT = keccak256("agentos.aggregator.v1");

    /// 0x AllowanceHolder: entry point and allowance target of the
    /// `/swap/allowance-holder` flow. Same address on Base, Robinhood Chain and
    /// Arbitrum One.
    address internal constant ALLOWANCE_HOLDER = 0x0000000000001fF3684f28c67538d4D072C22734;
    /// `exec(address,address,uint256,address,bytes)`.
    bytes4 internal constant EXEC = 0x2213bc0b;
    /// WETH9 `deposit()` and `withdraw(uint256)`.
    bytes4 internal constant DEPOSIT = 0xd0e30db0;
    bytes4 internal constant WITHDRAW = 0x2e1a7d4d;

    function run() external returns (AgentOSRouter router, AgentOSExecutor executor) {
        address owner = vm.envAddress("AGGREGATOR_OWNER");
        address feeRecipient = vm.envAddress("AGGREGATOR_FEE_RECIPIENT");
        uint256 feeBps = vm.envOr("AGGREGATOR_FEE_BPS", uint256(20));
        require(feeBps <= 100, "AGGREGATOR_FEE_BPS above the 100 bps cap");
        address weth = _weth();

        // A wrong address here is a source that can never work, and a source
        // id cannot be reused once it is taken.
        require(ALLOWANCE_HOLDER.code.length != 0, "AllowanceHolder has no code on this chain");
        require(weth.code.length != 0, "WETH has no code on this chain");

        address predictedRouter =
            _predict(type(AgentOSRouter).creationCode, abi.encode(owner, feeRecipient, uint16(feeBps)));
        address predictedAdapter = _predict(type(AgentOSWrapAdapter).creationCode, abi.encode(weth));

        vm.startBroadcast(owner);

        if (predictedRouter.code.length == 0) {
            router = new AgentOSRouter{salt: SALT}(owner, feeRecipient, uint16(feeBps));
            require(address(router) == predictedRouter, "Router landed at an unexpected address");
        } else {
            router = AgentOSRouter(predictedRouter);
            console2.log("Router already deployed, skipping");
        }
        executor = router.executor();

        bytes4[] memory exec = new bytes4[](1);
        exec[0] = EXEC;
        _addSourceOnce(executor, "0x", ALLOWANCE_HOLDER, exec);

        // The wrap source is the adapter, never WETH9 itself: WETH9's `withdraw`
        // spends its caller's balance with no allowance, which would let a
        // swapper unwrap anything the Executor held. The adapter's address
        // differs per chain (it takes that chain's WETH); nothing depends on it.
        AgentOSWrapAdapter adapter;
        if (predictedAdapter.code.length == 0) {
            adapter = new AgentOSWrapAdapter{salt: SALT}(weth);
            require(address(adapter) == predictedAdapter, "Adapter landed at an unexpected address");
        } else {
            adapter = AgentOSWrapAdapter(payable(predictedAdapter));
            console2.log("Wrap adapter already deployed, skipping");
        }
        bytes4[] memory wrap = new bytes4[](2);
        wrap[0] = DEPOSIT;
        wrap[1] = WITHDRAW;
        _addSourceOnce(executor, "wrap", address(adapter), wrap);

        vm.stopBroadcast();

        console2.log("chain id          ", block.chainid);
        console2.log("AGGREGATOR_ROUTER  ", address(router));
        console2.log("AGGREGATOR_EXECUTOR", address(executor));
        console2.log("wrap adapter       ", address(adapter));
        console2.log("owner              ", router.owner());
        console2.log("fee recipient      ", router.feeRecipient());
        console2.log("fee bps            ", router.feeBps());
    }

    /// Where the deterministic CREATE2 deployer puts `creationCode` built with
    /// `args` under `SALT`.
    function _predict(bytes memory creationCode, bytes memory args) internal pure returns (address) {
        return vm.computeCreate2Address(SALT, hashInitCode(creationCode, args), CREATE2_FACTORY);
    }

    /// Registers `id` unless it is there already. An id that exists but points
    /// somewhere else, or has been disabled or removed, is not this script's to
    /// repair: it stops.
    function _addSourceOnce(AgentOSExecutor executor, bytes32 id, address target, bytes4[] memory selectors) internal {
        (address callTo, address approveTo, AgentOSExecutor.SourceStatus status) = executor.getSource(id);
        if (status == AgentOSExecutor.SourceStatus.None) {
            executor.addSource(id, target, target, selectors);
            return;
        }

        require(
            status == AgentOSExecutor.SourceStatus.Active && callTo == target && approveTo == target,
            "source id already taken by a different or inactive entry"
        );
        for (uint256 i = 0; i < selectors.length; i++) {
            require(executor.isSelectorAllowed(id, selectors[i]), "source id registered without an expected selector");
        }
        console2.log("Source already registered, skipping:", vm.toString(id));
    }

    function _weth() internal view returns (address) {
        if (block.chainid == 8453) return 0x4200000000000000000000000000000000000006;
        if (block.chainid == 4663) return 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
        if (block.chainid == 42161) return 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
        revert("no WETH configured for this chain id");
    }
}
