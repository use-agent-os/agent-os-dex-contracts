// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {AgentOSBridge} from "../../src/AgentOSBridge.sol";
import {MockERC20, MockUSDT, FeeOnTransferToken} from "../mocks/MockTokens.sol";
import {
    MockRelayDepository,
    MockAcrossStore,
    RogueBridge,
    RejectingRecipient,
    ReentrantToken,
    ReentrantRecipient,
    StickyAllowanceToken
} from "../mocks/MockBridges.sol";

/// AgentOSBridge at 5 bps with a Relay-shaped and an Across-shaped source.
contract BridgeTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 internal constant RELAY = "relay";
    bytes32 internal constant ACROSS = "across";
    bytes32 internal constant ROGUE = "rogue";
    bytes32 internal constant ORDER = keccak256("order");
    uint16 internal constant FEE_BPS = 5;
    uint256 internal constant DEST = 42161;

    address internal owner = makeAddr("owner");
    address internal guardian = makeAddr("guardian");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal user = makeAddr("user");
    address internal recipient = makeAddr("recipient");
    address internal stranger = makeAddr("stranger");

    AgentOSBridge internal bridge;
    MockRelayDepository internal relay;
    MockAcrossStore internal across;
    RogueBridge internal rogue;
    MockERC20 internal usdc;

    event Bridged(
        address indexed sender,
        bytes32 indexed sourceId,
        bytes32 indexed orderId,
        address token,
        uint256 amountIn,
        uint256 feeAmount,
        uint256 netAmount,
        uint256 destinationChainId,
        address recipient
    );

    function setUp() public {
        bridge = new AgentOSBridge(owner, feeRecipient, FEE_BPS);
        relay = new MockRelayDepository();
        across = new MockAcrossStore();
        rogue = new RogueBridge();
        usdc = new MockERC20("USDC", 6);

        vm.startPrank(owner);
        bridge.setGuardian(guardian);
        bridge.addSource(RELAY, address(relay), AgentOSBridge.SourceKind.RelayDepository);
        bridge.addSource(ACROSS, address(across), AgentOSBridge.SourceKind.AcrossStore);
        vm.stopPrank();

        vm.deal(user, 1_000 ether);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _fee(uint256 amountIn) internal pure returns (uint256) {
        return (amountIn * FEE_BPS) / 10_000;
    }

    function _params(bytes32 sourceId, address token, uint256 amountIn)
        internal
        view
        returns (AgentOSBridge.BridgeParams memory)
    {
        return AgentOSBridge.BridgeParams({
            sourceId: sourceId,
            token: token,
            amountIn: amountIn,
            netAmount: amountIn - _fee(amountIn),
            orderId: ORDER,
            destinationChainId: DEST,
            recipient: recipient,
            deadline: block.timestamp + 300
        });
    }

    function _fund(uint256 amountIn) internal {
        usdc.mint(user, amountIn);
        vm.prank(user);
        usdc.approve(address(bridge), amountIn);
    }

    function _addRogue(AgentOSBridge.SourceKind kind, RogueBridge.Mode mode) internal {
        rogue.set(mode, bridge);
        vm.prank(owner);
        bridge.addSource(ROGUE, address(rogue), kind);
    }

    // ---------------------------------------------------------------------
    // Happy paths
    // ---------------------------------------------------------------------

    function test_relay_erc20_takesFeeAndDepositsTheRestForTheCaller() public {
        uint256 amountIn = 100_000_000;
        _fund(amountIn);

        vm.expectEmit(address(relay));
        emit MockRelayDepository.RelayErc20Deposit(user, address(usdc), 99_950_000, ORDER);
        vm.expectEmit(address(bridge));
        emit Bridged(user, RELAY, ORDER, address(usdc), amountIn, 50_000, 99_950_000, DEST, recipient);

        vm.prank(user);
        uint256 net = bridge.bridge(_params(RELAY, address(usdc), amountIn));

        assertEq(net, 99_950_000);
        assertEq(usdc.balanceOf(feeRecipient), 50_000);
        assertEq(usdc.balanceOf(address(relay)), 99_950_000);
        assertEq(usdc.balanceOf(user), 0);
        assertEq(usdc.balanceOf(address(bridge)), 0);
        assertEq(usdc.allowance(address(bridge), address(relay)), 0);
    }

    function test_relay_native_takesFeeAndDepositsTheRestForTheCaller() public {
        uint256 amountIn = 1 ether;

        vm.expectEmit(address(relay));
        emit MockRelayDepository.RelayNativeDeposit(user, 0.9995 ether, ORDER);
        vm.expectEmit(address(bridge));
        emit Bridged(user, RELAY, ORDER, NATIVE, amountIn, 0.0005 ether, 0.9995 ether, DEST, recipient);

        vm.prank(user);
        bridge.bridge{value: amountIn}(_params(RELAY, NATIVE, amountIn));

        assertEq(feeRecipient.balance, 0.0005 ether);
        assertEq(address(relay).balance, 0.9995 ether);
        assertEq(address(bridge).balance, 0);
    }

    function test_across_erc20_storesTheNetAmountUnderTheOrder() public {
        uint256 amountIn = 100_000_000;
        _fund(amountIn);

        vm.expectEmit(address(across));
        emit MockAcrossStore.Stored(ORDER, address(usdc), 99_950_000);
        vm.expectEmit(address(bridge));
        emit Bridged(user, ACROSS, ORDER, address(usdc), amountIn, 50_000, 99_950_000, DEST, recipient);

        vm.prank(user);
        bridge.bridge(_params(ACROSS, address(usdc), amountIn));

        assertEq(usdc.balanceOf(feeRecipient), 50_000);
        assertEq(usdc.balanceOf(address(across)), 99_950_000);
        assertEq(usdc.balanceOf(address(bridge)), 0);
        assertEq(usdc.allowance(address(bridge), address(across)), 0);
    }

    /// The coin goes to Across as value with `token` and `amount` zero; the
    /// mock refuses anything else, as the real escrow's calldata shows.
    function test_across_native_sendsValueWithZeroTokenAndAmount() public {
        uint256 amountIn = 1 ether;

        vm.expectEmit(address(across));
        emit MockAcrossStore.Stored(ORDER, address(0), 0.9995 ether);

        vm.prank(user);
        bridge.bridge{value: amountIn}(_params(ACROSS, NATIVE, amountIn));

        assertEq(feeRecipient.balance, 0.0005 ether);
        assertEq(address(across).balance, 0.9995 ether);
        assertEq(address(bridge).balance, 0);
    }

    function test_usdtShapedToken_bridges() public {
        MockUSDT usdt = new MockUSDT();
        usdt.mint(user, 100_000_000);
        vm.prank(user);
        usdt.approve(address(bridge), 100_000_000);

        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdt), 100_000_000));

        assertEq(usdt.balanceOf(address(relay)), 99_950_000);
        assertEq(usdt.balanceOf(feeRecipient), 50_000);
        assertEq(usdt.allowance(address(bridge), address(relay)), 0);
    }

    function test_zeroFee_depositsEverything() public {
        vm.prank(owner);
        bridge.setFee(0);
        _fund(100_000_000);

        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100_000_000);
        p.netAmount = 100_000_000;
        vm.prank(user);
        bridge.bridge(p);

        assertEq(usdc.balanceOf(address(relay)), 100_000_000);
        assertEq(usdc.balanceOf(feeRecipient), 0);
    }

    /// With no fee there is nothing to send the fee recipient, the coin included:
    /// one that refuses the coin does not get in the way.
    function test_zeroFee_native_depositsEverything() public {
        RejectingRecipient rejecting = new RejectingRecipient();
        vm.startPrank(owner);
        bridge.setFee(0);
        bridge.setFeeRecipient(address(rejecting));
        vm.stopPrank();

        AgentOSBridge.BridgeParams memory p = _params(RELAY, NATIVE, 1 ether);
        p.netAmount = 1 ether;
        vm.prank(user);
        bridge.bridge{value: 1 ether}(p);

        assertEq(address(relay).balance, 1 ether);
        assertEq(address(rejecting).balance, 0);
        assertEq(address(bridge).balance, 0);
    }

    /// An amount too small to owe a fee still bridges, in full.
    function test_dustAmount_owesNoFee() public {
        _fund(1_999);

        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 1_999));

        assertEq(usdc.balanceOf(address(relay)), 1_999);
        assertEq(usdc.balanceOf(feeRecipient), 0);
    }

    function testFuzz_feeSplit(uint256 amountIn, uint16 feeBps) public {
        amountIn = bound(amountIn, 1, type(uint128).max);
        feeBps = uint16(bound(feeBps, 0, 100));
        vm.prank(owner);
        bridge.setFee(feeBps);
        _fund(amountIn);

        uint256 fee = (amountIn * feeBps) / 10_000;
        AgentOSBridge.BridgeParams memory p = _params(ACROSS, address(usdc), amountIn);
        p.netAmount = amountIn - fee;
        vm.prank(user);
        bridge.bridge(p);

        assertEq(usdc.balanceOf(feeRecipient), fee);
        assertEq(usdc.balanceOf(address(across)), amountIn - fee);
        assertEq(usdc.balanceOf(address(bridge)), 0);
    }

    // ---------------------------------------------------------------------
    // Refusals
    // ---------------------------------------------------------------------

    function test_revert_expired() public {
        _fund(100);
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100);
        p.deadline = block.timestamp - 1;
        vm.expectRevert(AgentOSBridge.Expired.selector);
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_zeroAmount() public {
        vm.expectRevert(AgentOSBridge.ZeroAmount.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 0));
    }

    function test_revert_zeroOrderId() public {
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100);
        p.orderId = bytes32(0);
        vm.expectRevert(AgentOSBridge.ZeroOrderId.selector);
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_zeroRecipient() public {
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100);
        p.recipient = address(0);
        vm.expectRevert(AgentOSBridge.InvalidRecipient.selector);
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_destinationIsThisChainOrZero() public {
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100);
        p.destinationChainId = block.chainid;
        vm.expectRevert(AgentOSBridge.InvalidDestination.selector);
        vm.prank(user);
        bridge.bridge(p);

        p.destinationChainId = 0;
        vm.expectRevert(AgentOSBridge.InvalidDestination.selector);
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_unknownSource() public {
        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        vm.prank(user);
        bridge.bridge(_params("nope", address(usdc), 100));
    }

    /// The quote was for the net of a 5 bps fee. If the fee is something else
    /// by the time the call lands, the order is not funded with another amount.
    function test_revert_netAmountMismatch_afterFeeChange() public {
        _fund(100_000_000);
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100_000_000);

        vm.prank(owner);
        bridge.setFee(20);

        vm.expectRevert(abi.encodeWithSelector(AgentOSBridge.NetAmountMismatch.selector, 99_800_000, 99_950_000));
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_netAmountMismatch_callerCannotSkipTheFee() public {
        _fund(100_000_000);
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100_000_000);
        p.netAmount = 100_000_000;

        vm.expectRevert(abi.encodeWithSelector(AgentOSBridge.NetAmountMismatch.selector, 99_950_000, 100_000_000));
        vm.prank(user);
        bridge.bridge(p);
    }

    function test_revert_nativeValueMismatch() public {
        AgentOSBridge.BridgeParams memory p = _params(RELAY, NATIVE, 1 ether);
        vm.expectRevert(AgentOSBridge.InvalidValue.selector);
        vm.prank(user);
        bridge.bridge{value: 0.5 ether}(p);
    }

    function test_revert_valueSentWithErc20() public {
        _fund(100);
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100);
        vm.expectRevert(AgentOSBridge.InvalidValue.selector);
        vm.prank(user);
        bridge.bridge{value: 1}(p);
    }

    function test_revert_feeOnTransferToken() public {
        FeeOnTransferToken tax = new FeeOnTransferToken();
        tax.mint(user, 1 ether);
        vm.prank(user);
        tax.approve(address(bridge), 1 ether);

        vm.expectRevert(AgentOSBridge.InsufficientInput.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(tax), 1 ether));
    }

    function test_revert_nativeFeeRecipientRefuses() public {
        RejectingRecipient rejecting = new RejectingRecipient();
        vm.prank(owner);
        bridge.setFeeRecipient(address(rejecting));

        vm.expectRevert(AgentOSBridge.NativeTransferFailed.selector);
        vm.prank(user);
        bridge.bridge{value: 1 ether}(_params(RELAY, NATIVE, 1 ether));
    }

    function test_revert_whenPaused() public {
        vm.prank(guardian);
        bridge.pause();
        _fund(100);

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100));
    }

    /// Calldata sent with no approval moves nothing: the Bridge only ever
    /// pulls from its caller.
    function test_strangerCannotSpendAnotherUsersApproval() public {
        _fund(100_000_000);

        vm.expectRevert();
        vm.prank(stranger);
        bridge.bridge(_params(RELAY, address(usdc), 100_000_000));

        assertEq(usdc.balanceOf(user), 100_000_000);
    }

    // ---------------------------------------------------------------------
    // One order, one deposit
    // ---------------------------------------------------------------------

    /// A caller that retries a transaction it thought was lost does not fund
    /// the same order twice.
    function test_revert_sameOrderTwice() public {
        _fund(200_000_000);
        AgentOSBridge.BridgeParams memory p = _params(ACROSS, address(usdc), 100_000_000);

        vm.prank(user);
        bridge.bridge(p);
        assertTrue(bridge.isFunded(user, ACROSS, ORDER));

        vm.expectRevert(AgentOSBridge.OrderAlreadyFunded.selector);
        vm.prank(user);
        bridge.bridge(p);

        assertEq(usdc.balanceOf(user), 100_000_000);
        assertEq(usdc.balanceOf(address(across)), 99_950_000);
    }

    /// The mark is the caller's own: a stranger depositing dust under someone
    /// else's order id does not stop its owner from funding it, and the same id
    /// on the other source is another order.
    function test_orderIdIsPerCallerAndPerSource() public {
        usdc.mint(stranger, 1_999);
        vm.startPrank(stranger);
        usdc.approve(address(bridge), 1_999);
        bridge.bridge(_params(RELAY, address(usdc), 1_999));
        vm.stopPrank();

        assertFalse(bridge.isFunded(user, RELAY, ORDER));
        _fund(200_000_000);
        vm.startPrank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100_000_000));
        bridge.bridge(_params(ACROSS, address(usdc), 100_000_000));
        vm.stopPrank();

        assertEq(usdc.balanceOf(address(relay)), 99_950_000 + 1_999);
        assertEq(usdc.balanceOf(address(across)), 99_950_000);
    }

    /// A call that reverts leaves no mark, so the order can still be funded.
    function test_failedCallDoesNotUseUpTheOrder() public {
        AgentOSBridge.BridgeParams memory p = _params(RELAY, address(usdc), 100_000_000);
        vm.expectRevert();
        vm.prank(user);
        bridge.bridge(p);
        assertFalse(bridge.isFunded(user, RELAY, ORDER));

        _fund(100_000_000);
        vm.prank(user);
        bridge.bridge(p);
        assertTrue(bridge.isFunded(user, RELAY, ORDER));
    }

    // ---------------------------------------------------------------------
    // Hostile tokens and recipients
    // ---------------------------------------------------------------------

    function test_revert_tokenReenters() public {
        ReentrantToken evil = new ReentrantToken();
        evil.set(bridge);

        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(evil), 100_000_000));
    }

    function test_revert_feeRecipientReenters() public {
        ReentrantRecipient evil = new ReentrantRecipient();
        evil.set(bridge);
        vm.prank(owner);
        bridge.setFeeRecipient(address(evil));

        vm.expectRevert(AgentOSBridge.NativeTransferFailed.selector);
        vm.prank(user);
        bridge.bridge{value: 1 ether}(_params(RELAY, NATIVE, 1 ether));
    }

    /// Neither the zero address nor an account without code is a token.
    function test_revert_tokenWithoutCode() public {
        vm.expectRevert();
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(0), 100_000_000));

        vm.expectRevert();
        vm.prank(user);
        bridge.bridge(_params(RELAY, stranger, 100_000_000));
    }

    /// A token whose allowance does not run down as it is spent would leave
    /// the bridge approved after the call. The Bridge takes it back.
    function test_allowanceThatDoesNotRunDownIsCleared() public {
        StickyAllowanceToken sticky = new StickyAllowanceToken();
        sticky.mint(user, 100_000_000);
        vm.prank(user);
        sticky.approve(address(bridge), 100_000_000);

        vm.prank(user);
        bridge.bridge(_params(RELAY, address(sticky), 100_000_000));

        assertEq(sticky.balanceOf(address(relay)), 99_950_000);
        assertEq(sticky.allowance(address(bridge), address(relay)), 0);
    }

    // ---------------------------------------------------------------------
    // A source that misbehaves
    // ---------------------------------------------------------------------

    function test_revert_sourceTakesLessThanTheDeposit() public {
        _addRogue(AgentOSBridge.SourceKind.RelayDepository, RogueBridge.Mode.TakeHalf);
        _fund(100_000_000);

        vm.expectRevert(AgentOSBridge.DepositIncomplete.selector);
        vm.prank(user);
        bridge.bridge(_params(ROGUE, address(usdc), 100_000_000));

        assertEq(usdc.balanceOf(user), 100_000_000);
    }

    function test_revert_sourceTakesNothing() public {
        _addRogue(AgentOSBridge.SourceKind.AcrossStore, RogueBridge.Mode.TakeNothing);
        _fund(100_000_000);

        vm.expectRevert(AgentOSBridge.DepositIncomplete.selector);
        vm.prank(user);
        bridge.bridge(_params(ROGUE, address(usdc), 100_000_000));
    }

    function test_revert_sourceFailureBubblesUp() public {
        _addRogue(AgentOSBridge.SourceKind.RelayDepository, RogueBridge.Mode.Fail);
        _fund(100_000_000);

        vm.expectRevert(RogueBridge.RogueFailure.selector);
        vm.prank(user);
        bridge.bridge(_params(ROGUE, address(usdc), 100_000_000));

        assertEq(usdc.balanceOf(user), 100_000_000);
        assertEq(usdc.balanceOf(feeRecipient), 0);
    }

    function test_revert_sourceReenters() public {
        _addRogue(AgentOSBridge.SourceKind.AcrossStore, RogueBridge.Mode.Reenter);

        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        vm.prank(user);
        bridge.bridge{value: 1 ether}(_params(ROGUE, NATIVE, 1 ether));
    }

    /// The Bridge has no way to receive the coin, so a source cannot hand a
    /// deposit back to it and leave it stranded here.
    function test_revert_sourceSendsTheCoinBack() public {
        _addRogue(AgentOSBridge.SourceKind.RelayDepository, RogueBridge.Mode.SendCoinBack);

        vm.expectRevert();
        vm.prank(user);
        bridge.bridge{value: 1 ether}(_params(ROGUE, NATIVE, 1 ether));

        assertEq(address(bridge).balance, 0);
    }

    function test_plainCoinTransferIsRefused() public {
        vm.prank(user);
        (bool ok,) = address(bridge).call{value: 1 ether}("");
        assertFalse(ok);
    }

    /// A balance already sitting in the Bridge is not spent on a caller's
    /// deposit, and does not stop one.
    function test_strayBalanceIsLeftAlone() public {
        usdc.mint(address(bridge), 7_000_000);
        _fund(100_000_000);

        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100_000_000));

        assertEq(usdc.balanceOf(address(bridge)), 7_000_000);
        assertEq(usdc.balanceOf(address(relay)), 99_950_000);
    }

    // ---------------------------------------------------------------------
    // Sources
    // ---------------------------------------------------------------------

    function test_getSource() public view {
        (address target, AgentOSBridge.SourceKind kind, AgentOSBridge.SourceStatus status) = bridge.getSource(RELAY);
        assertEq(target, address(relay));
        assertEq(uint8(kind), uint8(AgentOSBridge.SourceKind.RelayDepository));
        assertEq(uint8(status), uint8(AgentOSBridge.SourceStatus.Active));
    }

    function test_addSource_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        bridge.addSource("x", address(relay), AgentOSBridge.SourceKind.RelayDepository);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        bridge.addSource("x", address(relay), AgentOSBridge.SourceKind.RelayDepository);
    }

    function test_addSource_refusesBadInput() public {
        vm.startPrank(owner);
        vm.expectRevert(AgentOSBridge.SourceExists.selector);
        bridge.addSource(RELAY, address(across), AgentOSBridge.SourceKind.AcrossStore);

        vm.expectRevert(AgentOSBridge.InvalidSource.selector);
        bridge.addSource(bytes32(0), address(relay), AgentOSBridge.SourceKind.RelayDepository);

        vm.expectRevert(AgentOSBridge.InvalidSource.selector);
        bridge.addSource("x", address(relay), AgentOSBridge.SourceKind.None);

        vm.expectRevert(AgentOSBridge.InvalidSource.selector);
        bridge.addSource("x", stranger, AgentOSBridge.SourceKind.RelayDepository);

        vm.expectRevert(AgentOSBridge.InvalidSource.selector);
        bridge.addSource("x", address(bridge), AgentOSBridge.SourceKind.RelayDepository);
        vm.stopPrank();
    }

    function test_disableSource_byGuardian_stopsItAndOwnerRestarts() public {
        vm.prank(guardian);
        bridge.disableSource(RELAY);

        _fund(100);
        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        bridge.enableSource(RELAY);

        vm.prank(owner);
        bridge.enableSource(RELAY);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100));
    }

    function test_disableSource_refusesStrangerAndInactive() public {
        vm.expectRevert(AgentOSBridge.NotGuardianOrOwner.selector);
        vm.prank(stranger);
        bridge.disableSource(RELAY);

        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        vm.prank(owner);
        bridge.disableSource("nope");

        vm.expectRevert(AgentOSBridge.SourceNotDisabled.selector);
        vm.prank(owner);
        bridge.enableSource(RELAY);
    }

    function test_removeSource_isForGood() public {
        vm.prank(owner);
        bridge.removeSource(RELAY);

        vm.startPrank(owner);
        vm.expectRevert(AgentOSBridge.SourceExists.selector);
        bridge.addSource(RELAY, address(relay), AgentOSBridge.SourceKind.RelayDepository);
        vm.expectRevert(AgentOSBridge.SourceNotDisabled.selector);
        bridge.enableSource(RELAY);
        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        bridge.removeSource(RELAY);
        vm.stopPrank();

        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        vm.prank(user);
        bridge.bridge(_params(RELAY, address(usdc), 100));
    }

    /// A source the guardian switched off can still be removed for good, and
    /// then cannot be switched back on.
    function test_removeSource_afterDisable_isForGood() public {
        vm.prank(guardian);
        bridge.disableSource(ACROSS);
        vm.prank(owner);
        bridge.removeSource(ACROSS);

        (,, AgentOSBridge.SourceStatus status) = bridge.getSource(ACROSS);
        assertEq(uint8(status), uint8(AgentOSBridge.SourceStatus.Removed));

        vm.expectRevert(AgentOSBridge.SourceNotDisabled.selector);
        vm.prank(owner);
        bridge.enableSource(ACROSS);

        vm.expectRevert(AgentOSBridge.SourceNotActive.selector);
        vm.prank(user);
        bridge.bridge{value: 1 ether}(_params(ACROSS, NATIVE, 1 ether));
    }

    function test_removeSource_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        bridge.removeSource(RELAY);
    }

    // ---------------------------------------------------------------------
    // Administration
    // ---------------------------------------------------------------------

    function test_constructor_refusesFeeAboveCapAndBadRecipient() public {
        vm.expectRevert(AgentOSBridge.FeeTooHigh.selector);
        new AgentOSBridge(owner, feeRecipient, 101);

        vm.expectRevert(AgentOSBridge.InvalidFeeRecipient.selector);
        new AgentOSBridge(owner, address(0), FEE_BPS);
    }

    function test_setFee() public {
        vm.prank(owner);
        bridge.setFee(100);
        assertEq(bridge.feeBps(), 100);

        vm.expectRevert(AgentOSBridge.FeeTooHigh.selector);
        vm.prank(owner);
        bridge.setFee(101);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        bridge.setFee(1);
    }

    function test_setFeeRecipient() public {
        vm.prank(owner);
        bridge.setFeeRecipient(stranger);
        assertEq(bridge.feeRecipient(), stranger);

        vm.startPrank(owner);
        vm.expectRevert(AgentOSBridge.InvalidFeeRecipient.selector);
        bridge.setFeeRecipient(address(0));
        vm.expectRevert(AgentOSBridge.InvalidFeeRecipient.selector);
        bridge.setFeeRecipient(address(bridge));
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        bridge.setFeeRecipient(stranger);
    }

    function test_pause_guardianStops_onlyOwnerRestarts() public {
        vm.expectRevert(AgentOSBridge.NotGuardianOrOwner.selector);
        vm.prank(stranger);
        bridge.pause();

        vm.prank(guardian);
        bridge.pause();

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        bridge.unpause();

        vm.prank(owner);
        bridge.unpause();
        assertFalse(bridge.paused());
    }

    function test_setGuardian_onlyOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        bridge.setGuardian(stranger);

        vm.prank(owner);
        bridge.setGuardian(stranger);
        assertEq(bridge.guardian(), stranger);
    }

    function test_ownership_isTwoStep_andCannotBeRenounced() public {
        vm.prank(owner);
        bridge.transferOwnership(stranger);
        assertEq(bridge.owner(), owner);

        vm.prank(stranger);
        bridge.acceptOwnership();
        assertEq(bridge.owner(), stranger);

        vm.expectRevert(AgentOSBridge.RenounceDisabled.selector);
        vm.prank(stranger);
        bridge.renounceOwnership();
    }

    function test_rescue() public {
        usdc.mint(address(bridge), 5_000_000);
        vm.deal(address(this), 1 ether);
        // The only way the coin gets in: a forced send.
        vm.deal(address(bridge), 1 ether);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        bridge.rescue(address(usdc), stranger, 5_000_000);

        vm.startPrank(owner);
        vm.expectRevert(AgentOSBridge.InvalidRecipient.selector);
        bridge.rescue(address(usdc), address(0), 5_000_000);

        bridge.rescue(address(usdc), stranger, 5_000_000);
        bridge.rescue(NATIVE, stranger, 1 ether);
        vm.stopPrank();

        assertEq(usdc.balanceOf(stranger), 5_000_000);
        assertEq(stranger.balance, 1 ether);
    }

    /// A rescue to an address that refuses the coin fails loudly and moves nothing.
    function test_rescue_revert_recipientRefusesTheCoin() public {
        RejectingRecipient rejecting = new RejectingRecipient();
        vm.deal(address(bridge), 1 ether);

        vm.expectRevert(AgentOSBridge.NativeTransferFailed.selector);
        vm.prank(owner);
        bridge.rescue(NATIVE, address(rejecting), 1 ether);

        assertEq(address(bridge).balance, 1 ether);
    }
}
