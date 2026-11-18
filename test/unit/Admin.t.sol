// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";
import {AgentOSWrapAdapter} from "../../src/AgentOSWrapAdapter.sol";
import {MockERC20, MockWETH} from "../mocks/MockTokens.sol";
import {MockSource, MockSpender} from "../mocks/MockSource.sol";
import {BaseTest} from "./Base.t.sol";

/// What the owner may change, what the guardian may stop, and what nobody else
/// may touch.
contract AdminTest is BaseTest {
    event FeeUpdated(uint16 previousBps, uint16 newBps);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event SourceAdded(bytes32 indexed id, address callTo, address approveTo, bytes4[] selectors);
    event SourceRemoved(bytes32 indexed id);
    event SourceDisabled(bytes32 indexed id);
    event SourceEnabled(bytes32 indexed id);

    uint256 internal constant AMOUNT_IN = 1 ether;
    uint256 internal constant OUT = 2_500e6;

    function _swapThrough(bytes32 sourceId, bytes memory data) internal {
        _fund(tokenA, AMOUNT_IN);
        AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
        p.sourceId = sourceId;
        vm.prank(user);
        router.swap(p, data);
    }

    // --- deployment -------------------------------------------------------

    function test_deploysAnExecutorBoundToTheRouter() public view {
        assertEq(executor.router(), address(router));
        assertEq(router.owner(), owner);
        assertEq(router.feeRecipient(), feeRecipient);
        assertEq(router.feeBps(), FEE_BPS);
        assertEq(router.MAX_FEE_BPS(), 100);
    }

    function test_constructorRejectsAFeeAboveTheCap() public {
        vm.expectRevert(AgentOSRouter.FeeTooHigh.selector);
        new AgentOSRouter(owner, feeRecipient, 101);
    }

    function test_constructorRejectsAZeroFeeRecipient() public {
        vm.expectRevert(AgentOSRouter.InvalidFeeRecipient.selector);
        new AgentOSRouter(owner, address(0), FEE_BPS);
    }

    // --- fee --------------------------------------------------------------

    function test_ownerChangesTheFee_andTheNextSwapUsesIt() public {
        vm.expectEmit(address(router));
        emit FeeUpdated(FEE_BPS, 50);
        vm.prank(owner);
        router.setFee(50);

        _swapThrough(MOCK, _sourceCall(address(tokenA), 0.995 ether, address(tokenB), OUT));

        assertEq(tokenA.balanceOf(feeRecipient), 0.005 ether);
    }

    function test_feeCannotExceedTheCap() public {
        vm.prank(owner);
        router.setFee(100);
        assertEq(router.feeBps(), 100);

        vm.expectRevert(AgentOSRouter.FeeTooHigh.selector);
        vm.prank(owner);
        router.setFee(101);
    }

    function test_onlyTheOwnerChangesTheFee() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        router.setFee(0);
    }

    function test_ownerChangesTheFeeRecipient() public {
        address next = makeAddr("nextRecipient");

        vm.expectEmit(address(router));
        emit FeeRecipientUpdated(feeRecipient, next);
        vm.prank(owner);
        router.setFeeRecipient(next);

        _swapThrough(MOCK, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));

        assertEq(tokenA.balanceOf(next), 0.002 ether);
        assertEq(tokenA.balanceOf(feeRecipient), 0);
    }

    function test_feeRecipientCannotBeZeroOrOneOfOurContracts() public {
        address[3] memory bad = [address(0), address(router), address(executor)];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(AgentOSRouter.InvalidFeeRecipient.selector);
            vm.prank(owner);
            router.setFeeRecipient(bad[i]);
        }
    }

    function test_onlyTheOwnerChangesTheFeeRecipient() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        router.setFeeRecipient(stranger);
    }

    // --- ownership --------------------------------------------------------

    function test_ownershipMovesInTwoSteps_andTheExecutorFollows() public {
        address safe = makeAddr("safe");
        vm.prank(owner);
        router.transferOwnership(safe);
        assertEq(router.owner(), owner, "not moved until accepted");

        vm.prank(safe);
        router.acceptOwnership();
        assertEq(router.owner(), safe);

        // The Executor has no owner of its own: it asks the Router.
        MockSource another = new MockSource(MockSpender(address(0)));
        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(owner);
        executor.addSource("late", address(another), address(another), _mockSelectors());

        vm.prank(safe);
        executor.addSource("late", address(another), address(another), _mockSelectors());
    }

    function test_ownershipCannotBeRenounced() public {
        vm.expectRevert(AgentOSRouter.RenounceDisabled.selector);
        vm.prank(owner);
        router.renounceOwnership();
    }

    // --- pause ------------------------------------------------------------

    function test_guardianPauses_butOnlyTheOwnerUnpauses() public {
        vm.prank(guardian);
        router.pause();
        assertTrue(router.paused());

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        router.unpause();

        vm.prank(owner);
        router.unpause();
        assertFalse(router.paused());
    }

    function test_ownerPauses() public {
        vm.prank(owner);
        router.pause();
        assertTrue(router.paused());
    }

    function test_strangersCannotPause() public {
        vm.expectRevert(AgentOSRouter.NotGuardianOrOwner.selector);
        vm.prank(stranger);
        router.pause();
    }

    function test_onlyTheOwnerNamesTheGuardian() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        vm.prank(guardian);
        router.setGuardian(stranger);
    }

    // --- sources ----------------------------------------------------------

    function test_ownerAddsASource_andSwapsCanUseIt() public {
        MockSource kyber = new MockSource(MockSpender(address(0)));
        bytes4[] memory selectors = _mockSelectors();

        vm.expectEmit(address(executor));
        emit SourceAdded("kyber", address(kyber), address(kyber), selectors);
        vm.prank(owner);
        executor.addSource("kyber", address(kyber), address(kyber), selectors);

        (address callTo, address approveTo, AgentOSExecutor.SourceStatus status) = executor.getSource("kyber");
        assertEq(callTo, address(kyber));
        assertEq(approveTo, address(kyber));
        assertTrue(status == AgentOSExecutor.SourceStatus.Active);
        assertTrue(executor.isSelectorAllowed("kyber", MockSource.swap.selector));

        _swapThrough("kyber", _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));
        assertEq(tokenA.balanceOf(address(kyber)), _net(AMOUNT_IN));
    }

    function test_onlyTheOwnerAddsASource() public {
        MockSource rogue = new MockSource(MockSpender(address(0)));

        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(guardian);
        executor.addSource("rogue", address(rogue), address(rogue), _mockSelectors());
    }

    function test_anExistingSourceCannotBeOverwritten() public {
        MockSource other = new MockSource(MockSpender(address(0)));

        vm.expectRevert(AgentOSExecutor.SourceExists.selector);
        vm.prank(owner);
        executor.addSource(MOCK, address(other), address(other), _mockSelectors());
    }

    function test_addSourceRejectsUnusableEntries() public {
        bytes4[] memory selectors = _mockSelectors();
        bytes4[] memory none = new bytes4[](0);

        vm.startPrank(owner);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource(bytes32(0), address(source), address(source), selectors);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("eoa", makeAddr("noCode"), address(source), selectors);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("empty", address(source), address(source), none);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("router", address(router), address(source), selectors);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("self", address(executor), address(source), selectors);

        vm.stopPrank();
    }

    function test_addSourceRejectsAnUnusableAllowanceTarget() public {
        bytes4[] memory selectors = _mockSelectors();

        vm.startPrank(owner);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("eoa", address(source), makeAddr("noCode"), selectors);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("router", address(source), address(router), selectors);

        vm.expectRevert(AgentOSExecutor.InvalidSource.selector);
        executor.addSource("self", address(source), address(executor), selectors);

        // None of the rejected ids was spent, and zero still means "no allowance".
        executor.addSource("eoa", address(source), address(0), selectors);
        (, address approveTo, AgentOSExecutor.SourceStatus status) = executor.getSource("eoa");
        assertEq(approveTo, address(0));
        assertTrue(status == AgentOSExecutor.SourceStatus.Active);

        vm.stopPrank();
    }

    function test_ownerRemovesASource_andSwapsThroughItRevert() public {
        vm.expectEmit(address(executor));
        emit SourceRemoved(MOCK);
        vm.prank(owner);
        executor.removeSource(MOCK);

        (,, AgentOSExecutor.SourceStatus status) = executor.getSource(MOCK);
        assertTrue(status == AgentOSExecutor.SourceStatus.Removed);

        _fund(tokenA, AMOUNT_IN);
        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_guardianDisablesASource_andSwapsThroughItRevert() public {
        vm.expectEmit(address(executor));
        emit SourceDisabled(MOCK);
        vm.prank(guardian);
        executor.disableSource(MOCK);

        (,, AgentOSExecutor.SourceStatus status) = executor.getSource(MOCK);
        assertTrue(status == AgentOSExecutor.SourceStatus.Disabled);
        assertFalse(executor.isSelectorAllowed(MOCK, MockSource.swap.selector));

        _fund(tokenA, AMOUNT_IN);
        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_ownerEnablesADisabledSource_unchanged() public {
        vm.prank(guardian);
        executor.disableSource(MOCK);

        vm.expectEmit(address(executor));
        emit SourceEnabled(MOCK);
        vm.prank(owner);
        executor.enableSource(MOCK);

        (address callTo, address approveTo, AgentOSExecutor.SourceStatus status) = executor.getSource(MOCK);
        assertEq(callTo, address(source));
        assertEq(approveTo, address(source));
        assertTrue(status == AgentOSExecutor.SourceStatus.Active);

        _swapThrough(MOCK, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));
    }

    function test_onlyTheOwnerEnablesASource() public {
        vm.prank(guardian);
        executor.disableSource(MOCK);

        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(guardian);
        executor.enableSource(MOCK);
    }

    function test_enableRejectsASourceThatIsNotDisabled() public {
        vm.startPrank(owner);

        vm.expectRevert(AgentOSExecutor.SourceNotDisabled.selector);
        executor.enableSource(MOCK);

        vm.expectRevert(AgentOSExecutor.SourceNotDisabled.selector);
        executor.enableSource("nope");

        executor.removeSource(MOCK);
        vm.expectRevert(AgentOSExecutor.SourceNotDisabled.selector);
        executor.enableSource(MOCK);

        vm.stopPrank();
    }

    function test_disableRejectsASourceThatIsNotActive() public {
        vm.startPrank(owner);
        executor.disableSource(MOCK);

        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        executor.disableSource(MOCK);

        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        executor.disableSource("nope");
        vm.stopPrank();
    }

    function test_strangersCannotDisableASource() public {
        vm.expectRevert(AgentOSExecutor.NotGuardianOrOwner.selector);
        vm.prank(stranger);
        executor.disableSource(MOCK);
    }

    function test_guardianCannotRemoveASource() public {
        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(guardian);
        executor.removeSource(MOCK);

        vm.prank(guardian);
        executor.disableSource(MOCK);

        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(guardian);
        executor.removeSource(MOCK);
    }

    function test_ownerRemovesADisabledSource_forGood() public {
        vm.startPrank(owner);
        executor.disableSource(MOCK);
        executor.removeSource(MOCK);

        (,, AgentOSExecutor.SourceStatus status) = executor.getSource(MOCK);
        assertTrue(status == AgentOSExecutor.SourceStatus.Removed);

        vm.expectRevert(AgentOSExecutor.SourceNotDisabled.selector);
        executor.enableSource(MOCK);
        vm.stopPrank();
    }

    function test_aRemovedIdCanNeverBeReused() public {
        MockSource replacement = new MockSource(MockSpender(address(0)));
        vm.startPrank(owner);
        executor.removeSource(MOCK);

        vm.expectRevert(AgentOSExecutor.SourceExists.selector);
        executor.addSource(MOCK, address(replacement), address(replacement), _mockSelectors());

        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        executor.removeSource(MOCK);
        vm.stopPrank();
    }

    function test_swapThroughAnUnknownSourceReverts() public {
        _fund(tokenA, AMOUNT_IN);
        AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
        p.sourceId = "nope";

        vm.expectRevert(AgentOSExecutor.SourceNotActive.selector);
        vm.prank(user);
        router.swap(p, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));
    }

    function test_aSelectorOutsideTheListReverts() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(
            abi.encodeWithSelector(AgentOSExecutor.SelectorNotAllowed.selector, MockSource.notWhitelisted.selector)
        );
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), abi.encodeCall(MockSource.notWhitelisted, ())
        );
    }

    function test_calldataShorterThanASelectorReverts() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(abi.encodeWithSelector(AgentOSExecutor.SelectorNotAllowed.selector, bytes4(0)));
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), hex"aabb");
    }

    // --- the Executor is not a public entry point --------------------------

    function test_onlyTheRouterCallsExecute() public {
        tokenA.mint(address(executor), AMOUNT_IN);

        vm.expectRevert(AgentOSExecutor.NotRouter.selector);
        vm.prank(user);
        executor.execute(
            MOCK,
            address(tokenA),
            address(tokenB),
            AMOUNT_IN,
            user,
            user,
            _sourceCall(address(tokenA), AMOUNT_IN, address(tokenB), OUT)
        );
    }

    function test_ownerRescuesStrayTokensAndNative() public {
        tokenA.mint(address(executor), 5 ether);
        vm.deal(address(executor), 2 ether);
        address treasury = makeAddr("treasury");

        vm.startPrank(owner);
        executor.rescue(address(tokenA), treasury, 5 ether);
        executor.rescue(NATIVE, treasury, 2 ether);
        vm.stopPrank();

        assertEq(tokenA.balanceOf(treasury), 5 ether);
        assertEq(treasury.balance, 2 ether);
    }

    function test_onlyTheOwnerRescues() public {
        tokenA.mint(address(executor), 5 ether);

        vm.expectRevert(AgentOSExecutor.NotOwner.selector);
        vm.prank(guardian);
        executor.rescue(address(tokenA), guardian, 5 ether);
    }

    // --- wrap / unwrap pays the fee too ------------------------------------

    function _addWrapSource() internal returns (MockWETH weth) {
        weth = new MockWETH();
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = MockWETH.deposit.selector;
        selectors[1] = MockWETH.withdraw.selector;
        // Never WETH9 itself: see AgentOSWrapAdapter.
        AgentOSWrapAdapter adapter = new AgentOSWrapAdapter(address(weth));
        vm.prank(owner);
        executor.addSource("wrap", address(adapter), address(adapter), selectors);
    }

    function test_wrappingNativeChargesTheFee() public {
        MockWETH weth = _addWrapSource();
        AgentOSRouter.SwapParams memory p = _params(NATIVE, address(weth), 1 ether, 0.998 ether);
        p.sourceId = "wrap";

        vm.prank(user);
        uint256 amountOut = router.swap{value: 1 ether}(p, abi.encodeCall(MockWETH.deposit, ()));

        assertEq(amountOut, 0.998 ether);
        assertEq(weth.balanceOf(recipient), 0.998 ether);
        assertEq(feeRecipient.balance, 0.002 ether);
    }

    function test_unwrappingChargesTheFee() public {
        MockWETH weth = _addWrapSource();
        vm.startPrank(user);
        weth.deposit{value: 1 ether}();
        weth.approve(address(router), 1 ether);
        vm.stopPrank();

        AgentOSRouter.SwapParams memory p = _params(address(weth), NATIVE, 1 ether, 0.998 ether);
        p.sourceId = "wrap";

        vm.prank(user);
        uint256 amountOut = router.swap(p, abi.encodeCall(MockWETH.withdraw, (0.998 ether)));

        assertEq(amountOut, 0.998 ether);
        assertEq(recipient.balance, 0.998 ether);
        assertEq(weth.balanceOf(feeRecipient), 0.002 ether);
    }

    // --- the wrap source cannot be used to empty the Executor ---------------

    /// WETH that reaches the Executor outside a swap — a mistaken transfer, or
    /// the output of 0x calldata someone replayed on their own — must not be
    /// collectable by unwrapping it. `withdraw` spends its caller's balance
    /// with no allowance, so a source that exposed it directly would let any
    /// swapper name the amount.
    function test_strayWethCannotBeUnwrappedBySellingAnUnrelatedToken() public {
        MockWETH weth = _addWrapSource();
        vm.deal(address(this), 5 ether);
        weth.deposit{value: 5 ether}();
        weth.transfer(address(executor), 5 ether);

        MockERC20 junk = new MockERC20("JUNK", 18);
        junk.mint(user, 1);
        AgentOSRouter.SwapParams memory p = _params(address(junk), NATIVE, 1, 5 ether);
        p.sourceId = "wrap";

        vm.startPrank(user);
        junk.approve(address(router), 1);
        vm.expectRevert();
        router.swap(p, abi.encodeCall(MockWETH.withdraw, (5 ether)));
        vm.stopPrank();

        assertEq(weth.balanceOf(address(executor)), 5 ether, "stray WETH untouched");
        assertEq(recipient.balance, 0);
    }

    function test_strayWethCannotBeUnwrappedBySellingOneWeiOfWeth() public {
        MockWETH weth = _addWrapSource();
        vm.deal(address(this), 5 ether);
        weth.deposit{value: 5 ether}();
        weth.transfer(address(executor), 5 ether);

        vm.startPrank(user);
        weth.deposit{value: 1}();
        weth.approve(address(router), 1);
        AgentOSRouter.SwapParams memory p = _params(address(weth), NATIVE, 1, 5 ether);
        p.sourceId = "wrap";
        vm.expectRevert();
        router.swap(p, abi.encodeCall(MockWETH.withdraw, (5 ether + 1)));
        vm.stopPrank();

        assertEq(weth.balanceOf(address(executor)), 5 ether, "stray WETH untouched");
    }

    /// The backstop behind the registry rule: whatever a source is, it may not
    /// leave the Executor with less of the sell token than it held before this
    /// swap's input arrived.
    function test_aSourceThatSpendsMoreInputThanTheSwapBroughtReverts() public {
        // Deliberately the unsafe registration: raw WETH9, `withdraw` exposed.
        MockWETH weth = new MockWETH();
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = MockWETH.withdraw.selector;
        vm.prank(owner);
        executor.addSource("rawweth", address(weth), address(0), selectors);

        vm.deal(address(this), 5 ether);
        weth.deposit{value: 5 ether}();
        weth.transfer(address(executor), 5 ether);

        vm.startPrank(user);
        weth.deposit{value: 1}();
        weth.approve(address(router), 1);
        AgentOSRouter.SwapParams memory p = _params(address(weth), NATIVE, 1, 1);
        p.sourceId = "rawweth";
        vm.expectRevert(AgentOSExecutor.InputOverspent.selector);
        router.swap(p, abi.encodeCall(MockWETH.withdraw, (5 ether + 1)));
        vm.stopPrank();
    }

    function test_rescueCannotSendToTheZeroAddress() public {
        vm.deal(address(executor), 1 ether);

        vm.expectRevert(AgentOSExecutor.InvalidRecipient.selector);
        vm.prank(owner);
        executor.rescue(NATIVE, address(0), 1 ether);
    }

    /// `rescue` shares the Executor's guard with `execute`: an owner that is
    /// also the contract being called mid-swap cannot lift the swap's funds.
    function test_rescueCannotRunInsideASwap() public {
        // Make the mock source the owner, so a call from it passes `onlyOwner`.
        vm.prank(owner);
        router.transferOwnership(address(source));
        vm.prank(address(source));
        router.acceptOwnership();

        _fund(tokenA, AMOUNT_IN);
        bytes memory steal = abi.encodeCall(AgentOSExecutor.rescue, (address(tokenA), stranger, _net(AMOUNT_IN)));

        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            abi.encodeCall(MockSource.reenter, (address(executor), steal))
        );
    }
}
