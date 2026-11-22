// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSBridge} from "../../src/AgentOSBridge.sol";
import {MockERC20} from "../mocks/MockTokens.sol";
import {MockRelayDepository, MockAcrossStore} from "../mocks/MockBridges.sol";

/// Drives the Bridge the way the outside world can: deposits of every token
/// shape into both sources, retries of an order already funded, donations to
/// the Bridge, and the owner moving the fee. It keeps its own ledger of what
/// should have happened.
contract BridgeHandler is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    AgentOSBridge public bridge;
    address[3] public tokens;
    bytes32[2] public sourceIds;
    address[2] public targets;
    address public owner;
    address public depositor = makeAddr("depositor");

    /// token => total fee the fee recipient should hold.
    mapping(address => uint256) public expectedFees;
    /// token => total donated straight to the Bridge.
    mapping(address => uint256) public donated;
    /// source target => token => total the source should have been handed.
    mapping(address => mapping(address => uint256)) public deposited;
    uint256 public bridges;
    uint256 public refusedRetries;

    /// The last order funded, kept so it can be tried again.
    AgentOSBridge.BridgeParams internal _last;

    constructor(
        AgentOSBridge bridge_,
        MockRelayDepository relay,
        MockAcrossStore across,
        MockERC20 tokenA,
        MockERC20 tokenB,
        address owner_
    ) {
        bridge = bridge_;
        tokens = [address(tokenA), address(tokenB), NATIVE];
        sourceIds = [bytes32("relay"), bytes32("across")];
        targets = [address(relay), address(across)];
        owner = owner_;
    }

    function deposit(uint256 tokenSeed, uint256 sourceSeed, uint256 amountIn) external {
        address token = tokens[tokenSeed % 3];
        uint256 s = sourceSeed % 2;
        amountIn = bound(amountIn, 1, 1e24);
        uint256 fee = (amountIn * bridge.feeBps()) / 10_000;

        AgentOSBridge.BridgeParams memory p = AgentOSBridge.BridgeParams({
            sourceId: sourceIds[s],
            token: token,
            amountIn: amountIn,
            netAmount: amountIn - fee,
            // One id per order, as a bridge hands them out.
            orderId: keccak256(abi.encode("order", bridges)),
            destinationChainId: 42161,
            recipient: depositor,
            deadline: block.timestamp
        });

        _send(p);

        expectedFees[token] += fee;
        deposited[targets[s]][token] += amountIn - fee;
        _last = p;
        bridges++;
    }

    /// The same order again, as a caller that thought its transaction was
    /// lost would send it. Funded and approved in full, so the only thing in
    /// its way is the Bridge remembering the order.
    function retry() external {
        if (bridges == 0) return;
        AgentOSBridge.BridgeParams memory p = _last;
        // Re-derived, so a fee the owner moved in between is not what stops it.
        p.netAmount = p.amountIn - (p.amountIn * bridge.feeBps()) / 10_000;
        p.deadline = block.timestamp;

        uint256 value = _fund(p);
        vm.expectRevert(AgentOSBridge.OrderAlreadyFunded.selector);
        vm.prank(depositor);
        bridge.bridge{value: value}(p);
        refusedRetries++;
    }

    function donate(uint256 tokenSeed, uint256 amount) external {
        address token = tokens[tokenSeed % 3];
        amount = bound(amount, 1, 1e24);
        if (token == NATIVE) {
            // The Bridge cannot be sent the coin; a forced send is the only way in.
            vm.deal(address(bridge), address(bridge).balance + amount);
        } else {
            MockERC20(token).mint(address(bridge), amount);
        }
        donated[token] += amount;
    }

    function setFee(uint16 bps) external {
        vm.prank(owner);
        bridge.setFee(uint16(bound(bps, 0, 100)));
    }

    function lastOrder() external view returns (bytes32 sourceId, bytes32 orderId) {
        return (_last.sourceId, _last.orderId);
    }

    function _fund(AgentOSBridge.BridgeParams memory p) private returns (uint256 value) {
        if (p.token == NATIVE) {
            vm.deal(depositor, depositor.balance + p.amountIn);
            return p.amountIn;
        }
        MockERC20(p.token).mint(depositor, p.amountIn);
        vm.prank(depositor);
        IERC20(p.token).approve(address(bridge), p.amountIn);
    }

    function _send(AgentOSBridge.BridgeParams memory p) private {
        uint256 value = _fund(p);
        vm.prank(depositor);
        bridge.bridge{value: value}(p);
    }
}

contract BridgeInvariantsTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    /// Holds a balance and an unlimited approval on the Bridge, and never acts.
    address internal bystander = makeAddr("bystander");

    AgentOSBridge internal bridge;
    MockRelayDepository internal relay;
    MockAcrossStore internal across;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    BridgeHandler internal handler;

    function setUp() public {
        bridge = new AgentOSBridge(owner, feeRecipient, 5);
        relay = new MockRelayDepository();
        across = new MockAcrossStore();
        tokenA = new MockERC20("AAA", 18);
        tokenB = new MockERC20("BBB", 6);

        vm.startPrank(owner);
        bridge.addSource("relay", address(relay), AgentOSBridge.SourceKind.RelayDepository);
        bridge.addSource("across", address(across), AgentOSBridge.SourceKind.AcrossStore);
        vm.stopPrank();

        tokenA.mint(bystander, 1_000 ether);
        tokenB.mint(bystander, 1_000e6);
        vm.startPrank(bystander);
        tokenA.approve(address(bridge), type(uint256).max);
        tokenB.approve(address(bridge), type(uint256).max);
        vm.stopPrank();

        handler = new BridgeHandler(bridge, relay, across, tokenA, tokenB, owner);
        targetContract(address(handler));
    }

    function _balance(address token, address account) internal view returns (uint256) {
        return token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }

    /// The Bridge holds exactly what was donated to it: no deposit leaves
    /// anything behind, and no deposit is made up out of a donation.
    function invariant_bridgeHoldsOnlyDonations() public view {
        assertEq(tokenA.balanceOf(address(bridge)), handler.donated(address(tokenA)));
        assertEq(tokenB.balanceOf(address(bridge)), handler.donated(address(tokenB)));
        assertEq(address(bridge).balance, handler.donated(NATIVE));
    }

    /// Every allowance the Bridge grants a source is gone by the time `bridge` returns.
    function invariant_bridgeLeavesNoAllowance() public view {
        assertEq(tokenA.allowance(address(bridge), address(relay)), 0);
        assertEq(tokenA.allowance(address(bridge), address(across)), 0);
        assertEq(tokenB.allowance(address(bridge), address(relay)), 0);
        assertEq(tokenB.allowance(address(bridge), address(across)), 0);
    }

    /// A standing approval on the Bridge is spendable by its owner alone.
    function invariant_bystanderIsUntouched() public view {
        assertEq(tokenA.balanceOf(bystander), 1_000 ether);
        assertEq(tokenB.balanceOf(bystander), 1_000e6);
        assertEq(tokenA.allowance(bystander, address(bridge)), type(uint256).max);
        assertEq(tokenB.allowance(bystander, address(bridge)), type(uint256).max);
    }

    /// The fee recipient has received floor(amountIn * feeBps / 10000) of the
    /// token for every deposit, and nothing else.
    function invariant_feesAreExact() public view {
        assertEq(tokenA.balanceOf(feeRecipient), handler.expectedFees(address(tokenA)));
        assertEq(tokenB.balanceOf(feeRecipient), handler.expectedFees(address(tokenB)));
        assertEq(feeRecipient.balance, handler.expectedFees(NATIVE));
    }

    /// Each source holds the amount less the fee of every deposit sent to it,
    /// to the wei: the order was quoted for that amount and no other.
    function invariant_sourcesHoldExactlyTheNetDeposits() public view {
        address[3] memory tokens = [address(tokenA), address(tokenB), NATIVE];
        for (uint256 i = 0; i < 3; i++) {
            assertEq(_balance(tokens[i], address(relay)), handler.deposited(address(relay), tokens[i]));
            assertEq(_balance(tokens[i], address(across)), handler.deposited(address(across), tokens[i]));
        }
    }

    /// An order the handler funded stays marked as funded.
    function invariant_fundedOrdersStayFunded() public view {
        if (handler.bridges() == 0) return;
        (bytes32 sourceId, bytes32 orderId) = handler.lastOrder();
        assertTrue(bridge.isFunded(handler.depositor(), sourceId, orderId));
    }

    function invariant_feeNeverExceedsTheCap() public view {
        assertLe(bridge.feeBps(), bridge.MAX_FEE_BPS());
    }

    /// Guards against the campaign passing only because every deposit reverted.
    function invariant_handlerActuallyBridges() public {
        handler.deposit(0, 0, 1 ether);
        handler.retry();
        assertGt(handler.bridges(), 0);
        assertGt(handler.refusedRetries(), 0);
    }
}
