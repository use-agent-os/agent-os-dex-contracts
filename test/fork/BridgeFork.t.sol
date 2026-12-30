// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AgentOSBridge, IRelayDepository, IAcrossStore} from "../../src/AgentOSBridge.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
}

/// Runs AgentOSBridge against the live Relay Depository and the live Across
/// escrow on a fork of each chain.
///
/// What it proves is the one thing the design rests on: a deposit made through
/// the Bridge is, to the bridge, the same deposit the user would have made
/// directly. Each case makes the deposit both ways from the same state and
/// requires the bridge contract's own events to match byte for byte — those
/// events are all Relay and Across have to go on when they match a deposit to
/// an order, and neither carries `msg.sender`.
///
/// No quote is fetched: both contracts accept any order id on-chain, and what
/// they do with an id nobody quoted is off-chain business this test cannot see.
/// Whether a real order funded this way is filled is checked end to end, with
/// real funds, not here.
///
/// Skipped unless the chain's RPC env var is set. Run with:
///   FORK_RPC_8453=... FORK_RPC_4663=... FORK_RPC_42161=... forge test --match-path 'test/fork/BridgeFork.t.sol'
abstract contract BridgeForkTest is Test {
    using SafeERC20 for IERC20;

    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    /// Same address on Base, Robinhood Chain and Arbitrum One.
    address internal constant RELAY_DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;
    address internal constant ACROSS_STORE = 0xC3C54DEB984E847949CB0400e0baDA8103e1F069;
    bytes32 internal constant RELAY = "relay";
    bytes32 internal constant ACROSS = "across-v5";
    bytes32 internal constant ORDER = keccak256("agentos.bridge.fork-test.order");
    uint16 internal constant FEE_BPS = 5;

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    /// A fresh address on purpose: well-known test keys are swept on live chains.
    address internal user = makeAddr("agentos-bridge-fork-user");

    AgentOSBridge internal bridge;
    bool internal forked;

    function _chainId() internal pure virtual returns (uint256);
    function _destination() internal pure virtual returns (uint256);
    function _weth() internal pure virtual returns (address);
    /// USDC, or USDG on Robinhood Chain.
    function _stable() internal pure virtual returns (address);
    /// Zero where the chain has no USDT.
    function _usdt() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(string.concat("FORK_RPC_", vm.toString(_chainId())), string(""));
        if (bytes(rpc).length == 0) return;

        vm.createSelectFork(rpc);
        forked = true;

        bridge = new AgentOSBridge(owner, feeRecipient, FEE_BPS);
        vm.startPrank(owner);
        bridge.addSource(RELAY, RELAY_DEPOSITORY, AgentOSBridge.SourceKind.RelayDepository);
        bridge.addSource(ACROSS, ACROSS_STORE, AgentOSBridge.SourceKind.AcrossStore);
        vm.stopPrank();

        vm.deal(user, 10 ether);
    }

    modifier onFork() {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _;
    }

    // ---------------------------------------------------------------------
    // Relay
    // ---------------------------------------------------------------------

    function test_relay_native() public onFork {
        _native(RELAY, RELAY_DEPOSITORY);
    }

    function test_relay_stable() public onFork {
        _erc20(RELAY, RELAY_DEPOSITORY, _stable(), 100_000_000);
    }

    function test_relay_usdt() public onFork {
        if (_usdt() == address(0)) {
            vm.skip(true);
            return;
        }
        _erc20(RELAY, RELAY_DEPOSITORY, _usdt(), 100_000_000);
    }

    // ---------------------------------------------------------------------
    // Across
    // ---------------------------------------------------------------------

    function test_across_native() public onFork {
        _native(ACROSS, ACROSS_STORE);
    }

    function test_across_stable() public onFork {
        _erc20(ACROSS, ACROSS_STORE, _stable(), 100_000_000);
    }

    function test_across_weth() public onFork {
        _erc20(ACROSS, ACROSS_STORE, _weth(), 0.01 ether);
    }

    function test_across_usdt() public onFork {
        if (_usdt() == address(0)) {
            vm.skip(true);
            return;
        }
        _erc20(ACROSS, ACROSS_STORE, _usdt(), 100_000_000);
    }

    // ---------------------------------------------------------------------
    // The comparison
    // ---------------------------------------------------------------------

    function _erc20(bytes32 sourceId, address target, address token, uint256 amountIn) private {
        uint256 fee = (amountIn * FEE_BPS) / 10_000;
        uint256 net = amountIn - fee;
        _fund(token, amountIn);
        uint256 targetBefore = IERC20(token).balanceOf(target);
        // Not assumed to be zero: the address a test contract deploys to is the
        // same for everyone who runs forge, and people have sent tokens to it.
        uint256 bridgeBefore = IERC20(token).balanceOf(address(bridge));
        uint256 snapshot = vm.snapshotState();

        // The deposit the user would make with no Bridge in the way.
        vm.startPrank(user);
        IERC20(token).forceApprove(target, net);
        vm.recordLogs();
        if (sourceId == RELAY) {
            IRelayDepository(target).depositErc20(user, token, net, ORDER);
        } else {
            IAcrossStore(target).store(ORDER, token, net);
        }
        vm.stopPrank();
        Vm.Log[] memory direct = _logsOf(target);
        assertEq(IERC20(token).balanceOf(target) - targetBefore, net, "direct deposit amount");

        vm.revertToState(snapshot);

        vm.startPrank(user);
        IERC20(token).forceApprove(address(bridge), amountIn);
        vm.recordLogs();
        bridge.bridge(_params(sourceId, token, amountIn, net));
        vm.stopPrank();
        Vm.Log[] memory wrapped = _logsOf(target);

        assertEq(IERC20(token).balanceOf(target) - targetBefore, net, "bridge received the net amount");
        assertEq(IERC20(token).balanceOf(feeRecipient), fee, "fee");
        assertEq(IERC20(token).balanceOf(user), 0, "user spent the gross amount");
        assertEq(IERC20(token).balanceOf(address(bridge)), bridgeBefore, "the Bridge kept nothing");
        assertEq(IERC20(token).allowance(address(bridge), target), 0, "no allowance left behind");
        _assertSameLogs(direct, wrapped);
    }

    function _native(bytes32 sourceId, address target) private {
        uint256 amountIn = 0.01 ether;
        uint256 fee = (amountIn * FEE_BPS) / 10_000;
        uint256 net = amountIn - fee;
        uint256 targetBefore = target.balance;
        uint256 bridgeBefore = address(bridge).balance;
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        vm.prank(user);
        if (sourceId == RELAY) {
            IRelayDepository(target).depositNative{value: net}(user, ORDER);
        } else {
            IAcrossStore(target).store{value: net}(ORDER, address(0), 0);
        }
        Vm.Log[] memory direct = _logsOf(target);

        vm.revertToState(snapshot);

        vm.recordLogs();
        vm.prank(user);
        bridge.bridge{value: amountIn}(_params(sourceId, NATIVE, amountIn, net));
        Vm.Log[] memory wrapped = _logsOf(target);

        assertEq(feeRecipient.balance, fee, "fee");
        assertEq(address(bridge).balance, bridgeBefore, "the Bridge kept nothing");
        // Relay's Depository keeps the coin; Across's escrow may wrap it or
        // move it on within the same call, so only the Depository's balance is
        // a fair thing to assert.
        if (sourceId == RELAY) assertEq(target.balance - targetBefore, net, "bridge received the net amount");
        _assertSameLogs(direct, wrapped);
    }

    function _params(bytes32 sourceId, address token, uint256 amountIn, uint256 net)
        private
        view
        returns (AgentOSBridge.BridgeParams memory)
    {
        return AgentOSBridge.BridgeParams({
            sourceId: sourceId,
            token: token,
            amountIn: amountIn,
            netAmount: net,
            orderId: ORDER,
            destinationChainId: _destination(),
            recipient: user,
            deadline: block.timestamp + 300
        });
    }

    function _fund(address token, uint256 amount) private {
        if (token == _weth()) {
            vm.prank(user);
            IWETH(token).deposit{value: amount}();
        } else {
            deal(token, user, amount);
        }
        assertEq(IERC20(token).balanceOf(user), amount, "funding");
    }

    /// The events `emitter` logged since `vm.recordLogs()`.
    function _logsOf(address emitter) private returns (Vm.Log[] memory out) {
        Vm.Log[] memory all = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i = 0; i < all.length; i++) {
            if (all[i].emitter == emitter) count++;
        }
        out = new Vm.Log[](count);
        count = 0;
        for (uint256 i = 0; i < all.length; i++) {
            if (all[i].emitter == emitter) out[count++] = all[i];
        }
    }

    function _assertSameLogs(Vm.Log[] memory direct, Vm.Log[] memory wrapped) private pure {
        assertGt(direct.length, 0, "the bridge logged nothing for a direct deposit");
        assertEq(direct.length, wrapped.length, "event count");
        for (uint256 i = 0; i < direct.length; i++) {
            assertEq(keccak256(abi.encode(direct[i].topics)), keccak256(abi.encode(wrapped[i].topics)), "event topics");
            assertEq(direct[i].data, wrapped[i].data, "event data");
        }
    }
}

contract BaseBridgeForkTest is BridgeForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 8453;
    }

    function _destination() internal pure override returns (uint256) {
        return 42161;
    }

    function _weth() internal pure override returns (address) {
        return 0x4200000000000000000000000000000000000006;
    }

    function _stable() internal pure override returns (address) {
        return 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    }

    function _usdt() internal pure override returns (address) {
        return 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;
    }
}

contract RobinhoodBridgeForkTest is BridgeForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 4663;
    }

    function _destination() internal pure override returns (uint256) {
        return 8453;
    }

    function _weth() internal pure override returns (address) {
        return 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    }

    function _stable() internal pure override returns (address) {
        return 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    }

    function _usdt() internal pure override returns (address) {
        return address(0);
    }
}

contract ArbitrumBridgeForkTest is BridgeForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 42161;
    }

    function _destination() internal pure override returns (uint256) {
        return 4663;
    }

    function _weth() internal pure override returns (address) {
        return 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    }

    function _stable() internal pure override returns (address) {
        return 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    }

    function _usdt() internal pure override returns (address) {
        return 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;
    }
}
