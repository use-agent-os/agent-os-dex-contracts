// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";

import {AgentOSBridge} from "../src/AgentOSBridge.sol";

/// Deploys AgentOSBridge and registers its two sources, Relay and Across.
///
/// The Bridge goes through the deterministic CREATE2 deployer, so its address
/// depends only on the salt, the bytecode and the constructor arguments. Run
/// this with the SAME three values on every chain and it lands on the same
/// address everywhere — which is what lets the gateway carry one
/// `AGGREGATOR_BRIDGE` for all chains. Both bridges' own contracts are at one
/// address on Base, Robinhood Chain and Arbitrum One too.
///
/// Environment:
///   AGGREGATOR_OWNER          initial owner. Must be the broadcasting account,
///                             because registering sources is owner-only. Hand
///                             ownership to a Safe afterwards (two-step).
///   AGGREGATOR_FEE_RECIPIENT  where fees are sent.
///   BRIDGE_FEE_BPS            optional, default 5. At most 100.
///
/// Safe to run again. Each step is skipped when its result is already on
/// chain, so a run that stopped half way — or found that someone else had
/// already deployed the same bytecode with the same salt, which anyone can do —
/// picks up where things stand. A CREATE2 address is a hash of the code and
/// its constructor arguments, so a contract found there is the one this script
/// would have deployed.
///
/// Dry run (prints the address, sends nothing):
///   forge script script/DeployBridge.s.sol --rpc-url <rpc> --sender $AGGREGATOR_OWNER
/// For real, add: --broadcast --account <keystore name>
contract DeployBridge is Script {
    /// Change this and the address changes. Bump it for a new deployment of
    /// changed code rather than reusing it.
    bytes32 internal constant SALT = keccak256("agentos.bridge.v1");

    /// Relay's Depository: what `POST /quote/v2` names as the deposit target
    /// with `explicitDeposit: true`. Same address on all three chains.
    address internal constant RELAY_DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;
    /// Across V5's deposit contract (`PrefundedAdapter`): the target of the
    /// `prefunded-store` transaction in `POST /v1/quotes`. Same address on all
    /// three chains. Across redeploys it from time to time, and a source id is
    /// written once, so each new address goes in under a new id: `across` was
    /// 0x794dBdbDBFd3f8A3b887F4513bf5FF29edD04a94.
    address internal constant ACROSS_STORE = 0xC3C54DEB984E847949CB0400e0baDA8103e1F069;

    function run() external returns (AgentOSBridge bridge) {
        address owner = vm.envAddress("AGGREGATOR_OWNER");
        address feeRecipient = vm.envAddress("AGGREGATOR_FEE_RECIPIENT");
        uint256 feeBps = vm.envOr("BRIDGE_FEE_BPS", uint256(5));
        require(feeBps <= 100, "BRIDGE_FEE_BPS above the 100 bps cap");
        require(
            block.chainid == 8453 || block.chainid == 4663 || block.chainid == 42161,
            "the source addresses were verified on Base, Robinhood Chain and Arbitrum One only"
        );

        // A wrong address here is a source that can never work, and a source
        // id cannot be reused once it is taken.
        require(RELAY_DEPOSITORY.code.length != 0, "Relay Depository has no code on this chain");
        require(ACROSS_STORE.code.length != 0, "Across deposit contract has no code on this chain");

        address predicted = vm.computeCreate2Address(
            SALT,
            hashInitCode(type(AgentOSBridge).creationCode, abi.encode(owner, feeRecipient, uint16(feeBps))),
            CREATE2_FACTORY
        );

        vm.startBroadcast(owner);

        if (predicted.code.length == 0) {
            bridge = new AgentOSBridge{salt: SALT}(owner, feeRecipient, uint16(feeBps));
            require(address(bridge) == predicted, "Bridge landed at an unexpected address");
        } else {
            bridge = AgentOSBridge(predicted);
            console2.log("Bridge already deployed, skipping");
        }

        _addSourceOnce(bridge, "relay", RELAY_DEPOSITORY, AgentOSBridge.SourceKind.RelayDepository);
        _addSourceOnce(bridge, "across-v5", ACROSS_STORE, AgentOSBridge.SourceKind.AcrossStore);

        vm.stopBroadcast();

        console2.log("chain id         ", block.chainid);
        console2.log("AGGREGATOR_BRIDGE", address(bridge));
        console2.log("owner            ", bridge.owner());
        console2.log("fee recipient    ", bridge.feeRecipient());
        console2.log("fee bps          ", bridge.feeBps());
    }

    /// Registers `id` unless it is there already. An id that exists but points
    /// somewhere else, or has been disabled or removed, is not this script's to
    /// repair: it stops.
    function _addSourceOnce(AgentOSBridge bridge, bytes32 id, address target, AgentOSBridge.SourceKind kind) internal {
        (address registered, AgentOSBridge.SourceKind registeredKind, AgentOSBridge.SourceStatus status) =
            bridge.getSource(id);
        if (status == AgentOSBridge.SourceStatus.None) {
            bridge.addSource(id, target, kind);
            return;
        }

        require(
            status == AgentOSBridge.SourceStatus.Active && registered == target && registeredKind == kind,
            "source id already taken by a different or inactive entry"
        );
        console2.log("Source already registered, skipping:", vm.toString(id));
    }
}
