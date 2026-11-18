// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";
import {MockERC20, MockUSDT, MockWETH, FeeOnTransferToken} from "../mocks/MockTokens.sol";
import {MockSource, MockSpender} from "../mocks/MockSource.sol";
import {BaseTest} from "./Base.t.sol";

contract RouterSwapTest is BaseTest {
    event Swapped(
        address indexed sender,
        address indexed recipient,
        bytes32 indexed sourceId,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 feeAmount,
        uint256 amountOut,
        uint256 refunded,
        bytes32 quoteId
    );

    uint256 internal constant AMOUNT_IN = 1 ether;
    uint256 internal constant OUT = 2_500e6;

    // --- the happy paths -------------------------------------------------

    function test_erc20ToErc20_takesTheFeeUpFrontAndDeliversTheOutput() public {
        _fund(tokenA, AMOUNT_IN);

        vm.prank(user);
        uint256 amountOut = router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );

        assertEq(amountOut, OUT, "returned amountOut");
        assertEq(tokenA.balanceOf(user), 0, "user paid the gross amount");
        assertEq(tokenA.balanceOf(feeRecipient), 0.002 ether, "20 bps of the sell token");
        assertEq(tokenA.balanceOf(address(source)), 0.998 ether, "the source got the net amount");
        assertEq(tokenB.balanceOf(recipient), OUT, "recipient got the whole output");
    }

    function test_nativeToErc20_takesTheFeeInNative() public {
        uint256 userBefore = user.balance;

        vm.prank(user);
        router.swap{value: AMOUNT_IN}(
            _params(NATIVE, address(tokenB), AMOUNT_IN, OUT), _sourceCall(NATIVE, _net(AMOUNT_IN), address(tokenB), OUT)
        );

        assertEq(userBefore - user.balance, AMOUNT_IN, "user paid the gross amount");
        assertEq(feeRecipient.balance, 0.002 ether, "20 bps in native");
        assertEq(tokenB.balanceOf(recipient), OUT);
    }

    function test_erc20ToNative_deliversNativeToTheRecipient() public {
        _fund(tokenA, AMOUNT_IN);

        vm.prank(user);
        uint256 amountOut = router.swap(
            _params(address(tokenA), NATIVE, AMOUNT_IN, 0.5 ether),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), NATIVE, 0.5 ether)
        );

        assertEq(amountOut, 0.5 ether);
        assertEq(recipient.balance, 0.5 ether);
        assertEq(tokenA.balanceOf(feeRecipient), 0.002 ether);
    }

    function test_emitsSwapped() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectEmit(address(router));
        emit Swapped(
            user, recipient, MOCK, address(tokenA), address(tokenB), AMOUNT_IN, 0.002 ether, OUT, 0, bytes32("quote")
        );

        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_zeroFee_sendsEverythingToTheSwap() public {
        vm.prank(owner);
        router.setFee(0);
        _fund(tokenA, AMOUNT_IN);

        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), AMOUNT_IN, address(tokenB), OUT)
        );

        assertEq(tokenA.balanceOf(feeRecipient), 0);
        assertEq(tokenA.balanceOf(address(source)), AMOUNT_IN);
    }

    function testFuzz_feeIsTheFloorOfAmountTimesBps(uint256 amountIn, uint16 bps) public {
        amountIn = bound(amountIn, 1, 1e30);
        bps = uint16(bound(bps, 0, 100));
        vm.prank(owner);
        router.setFee(bps);
        _fund(tokenA, amountIn);

        uint256 fee = (amountIn * bps) / 10_000;

        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), amountIn, 1),
            _sourceCall(address(tokenA), amountIn - fee, address(tokenB), 1)
        );

        assertEq(tokenA.balanceOf(feeRecipient), fee);
        assertEq(tokenA.balanceOf(address(source)), amountIn - fee);
        assertEq(tokenA.balanceOf(user), 0);
    }

    function test_usdtStyleToken_swapsAndLeavesNoAllowanceBehind() public {
        MockUSDT usdt = new MockUSDT();
        usdt.mint(user, 1_000e6);
        vm.prank(user);
        usdt.approve(address(router), 1_000e6);

        vm.prank(user);
        router.swap(
            _params(address(usdt), address(tokenB), 1_000e6, OUT),
            _sourceCall(address(usdt), 998e6, address(tokenB), OUT)
        );

        assertEq(usdt.balanceOf(feeRecipient), 2e6);
        assertEq(usdt.balanceOf(address(source)), 998e6);
        assertEq(usdt.allowance(address(executor), address(source)), 0);
    }

    function test_separateSpender_approvesTheSpenderNotTheRouter() public {
        MockSpender spender = new MockSpender();
        MockSource viaSpender = new MockSource(spender);
        spender.setSource(address(viaSpender));
        vm.prank(owner);
        executor.addSource("spender", address(viaSpender), address(spender), _mockSelectors());

        _fund(tokenA, AMOUNT_IN);
        AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
        p.sourceId = "spender";

        vm.prank(user);
        router.swap(p, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));

        assertEq(tokenA.balanceOf(address(viaSpender)), _net(AMOUNT_IN));
        assertEq(tokenB.balanceOf(recipient), OUT);
        assertEq(tokenA.allowance(address(executor), address(spender)), 0);
    }

    // --- nothing is left behind -----------------------------------------

    function test_leavesNoBalanceOrAllowanceOnEitherContract() public {
        _fund(tokenA, AMOUNT_IN);

        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );

        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(tokenA.balanceOf(address(executor)), 0);
        assertEq(tokenB.balanceOf(address(executor)), 0);
        assertEq(tokenA.allowance(address(executor), address(source)), 0);
        assertEq(tokenA.allowance(user, address(router)), 0, "exact approval fully consumed");
    }

    function test_refundsInputTheSourceDidNotPull() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectEmit(address(router));
        emit Swapped(
            user,
            recipient,
            MOCK,
            address(tokenA),
            address(tokenB),
            AMOUNT_IN,
            0.002 ether,
            OUT,
            0.398 ether,
            bytes32("quote")
        );

        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), 0.6 ether, address(tokenB), OUT)
        );

        assertEq(tokenA.balanceOf(user), 0.398 ether, "unspent net amount comes back");
        assertEq(tokenA.balanceOf(address(executor)), 0);
    }

    function test_refundsNativeTheSourceSentBack() public {
        uint256 userBefore = user.balance;

        vm.prank(user);
        router.swap{value: AMOUNT_IN}(
            _params(NATIVE, address(tokenB), AMOUNT_IN, OUT), _sourceCall(NATIVE, 0.6 ether, address(tokenB), OUT)
        );

        assertEq(userBefore - user.balance, 0.602 ether, "0.6 swapped + 0.002 fee");
        assertEq(address(executor).balance, 0);
        assertEq(address(router).balance, 0);
    }

    function test_strayBalancesOnTheExecutorAreNeverPaidOut() public {
        tokenA.mint(address(executor), 7 ether);
        tokenB.mint(address(executor), 9_000e6);
        vm.deal(address(executor), 3 ether);
        _fund(tokenA, AMOUNT_IN);

        vm.prank(user);
        uint256 amountOut = router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), 0.6 ether, address(tokenB), OUT)
        );

        assertEq(amountOut, OUT, "only this swap's output");
        assertEq(tokenB.balanceOf(recipient), OUT);
        assertEq(tokenA.balanceOf(user), 0.398 ether, "only this swap's leftover");
        assertEq(tokenA.balanceOf(address(executor)), 7 ether, "stray input untouched");
        assertEq(tokenB.balanceOf(address(executor)), 9_000e6, "stray output untouched");
        assertEq(address(executor).balance, 3 ether, "stray native untouched");
    }

    // --- awkward tokens ---------------------------------------------------

    function test_feeOnTransferInput_reverts() public {
        FeeOnTransferToken tax = new FeeOnTransferToken();
        tax.mint(user, AMOUNT_IN);
        vm.prank(user);
        tax.approve(address(router), AMOUNT_IN);

        vm.expectRevert(AgentOSRouter.InsufficientInput.selector);
        vm.prank(user);
        router.swap(
            _params(address(tax), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tax), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    /// The same token with some of it already lying on the Executor. The stray
    /// balance must not make up for what the transfer tax took.
    function test_feeOnTransferInput_revertsEvenWhenAStrayBalanceCouldCoverTheShortfall() public {
        FeeOnTransferToken tax = new FeeOnTransferToken();
        tax.mint(address(executor), 1 ether);
        tax.mint(user, 100 ether);
        vm.prank(user);
        tax.approve(address(router), 100 ether);

        vm.expectRevert(AgentOSRouter.InsufficientInput.selector);
        vm.prank(user);
        router.swap(
            _params(address(tax), address(tokenB), 100 ether, OUT),
            _sourceCall(address(tax), 99.8 ether, address(tokenB), OUT)
        );

        assertEq(tax.balanceOf(address(executor)), 1 ether, "stray balance untouched");
    }

    function test_usdtStyleToken_partialFillResetsTheAllowanceAndRefunds() public {
        MockUSDT usdt = new MockUSDT();
        usdt.mint(user, 1_000e6);
        vm.prank(user);
        usdt.approve(address(router), 1_000e6);

        vm.prank(user);
        router.swap(
            _params(address(usdt), address(tokenB), 1_000e6, OUT),
            _sourceCall(address(usdt), 600e6, address(tokenB), OUT)
        );

        assertEq(usdt.balanceOf(user), 398e6, "unspent net amount refunded");
        assertEq(usdt.allowance(address(executor), address(source)), 0, "leftover allowance cleared");
        assertEq(usdt.balanceOf(address(executor)), 0);
    }

    function test_outputPaidStraightToTheRecipientCounts() public {
        _fund(tokenA, AMOUNT_IN);
        bytes memory data =
            abi.encodeCall(MockSource.swap, (address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT, recipient));

        vm.prank(user);
        uint256 amountOut = router.swap(_params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), data);

        assertEq(amountOut, OUT);
        assertEq(tokenB.balanceOf(recipient), OUT);
    }

    function test_swapsAtExactlyTheDeadline() public {
        _fund(tokenA, AMOUNT_IN);
        AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
        vm.warp(p.deadline);

        vm.prank(user);
        router.swap(p, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));

        assertEq(tokenB.balanceOf(recipient), OUT);
    }

    function test_feeOnTransferOutput_isMeasuredAtTheRecipient() public {
        FeeOnTransferToken tax = new FeeOnTransferToken();
        _fund(tokenA, AMOUNT_IN);

        // The source mints 100 to the Executor; the hop to the recipient loses 1%.
        vm.prank(user);
        uint256 amountOut = router.swap(
            _params(address(tokenA), address(tax), AMOUNT_IN, 99 ether),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tax), 100 ether)
        );

        assertEq(amountOut, 99 ether, "what the recipient actually holds");
        assertEq(tax.balanceOf(recipient), 99 ether);
    }

    function test_feeOnTransferOutput_revertsWhenTheRecipientEndsUpShort() public {
        FeeOnTransferToken tax = new FeeOnTransferToken();
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, 99 ether, 100 ether));
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tax), AMOUNT_IN, 100 ether),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tax), 100 ether)
        );
    }

    // --- refusals ---------------------------------------------------------

    function test_revertsWhenTheOutputIsBelowTheMinimum() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, OUT - 1, OUT));
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT - 1)
        );
    }

    function test_revertsWhenTheOutputIsPaidToSomeoneElse() public {
        _fund(tokenA, AMOUNT_IN);
        bytes memory data =
            abi.encodeCall(MockSource.swap, (address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT, stranger));

        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, 0, OUT));
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), data);
    }

    function test_revertsAfterTheDeadline() public {
        _fund(tokenA, AMOUNT_IN);
        AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
        vm.warp(p.deadline + 1);

        vm.expectRevert(AgentOSRouter.Expired.selector);
        vm.prank(user);
        router.swap(p, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));
    }

    function test_revertsOnZeroAmountIn() public {
        vm.expectRevert(AgentOSRouter.ZeroAmount.selector);
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenB), 0, OUT), "");
    }

    function test_revertsOnZeroMinAmountOut() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(AgentOSRouter.ZeroMinAmountOut.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, 0),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_revertsWhenBothTokensAreTheSame() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(AgentOSRouter.SameToken.selector);
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenA), AMOUNT_IN, OUT), "");
    }

    function test_revertsOnAnUnusableRecipient() public {
        _fund(tokenA, AMOUNT_IN);
        address[3] memory bad = [address(0), address(router), address(executor)];

        for (uint256 i = 0; i < bad.length; i++) {
            AgentOSRouter.SwapParams memory p = _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT);
            p.recipient = bad[i];

            vm.expectRevert(AgentOSRouter.InvalidRecipient.selector);
            vm.prank(user);
            router.swap(p, _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT));
        }
    }

    function test_revertsWhenNativeValueDoesNotMatchAmountIn() public {
        vm.expectRevert(AgentOSRouter.InvalidValue.selector);
        vm.prank(user);
        router.swap{value: AMOUNT_IN - 1}(
            _params(NATIVE, address(tokenB), AMOUNT_IN, OUT), _sourceCall(NATIVE, _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_revertsWhenValueIsSentWithAnErc20Sell() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(AgentOSRouter.InvalidValue.selector);
        vm.prank(user);
        router.swap{value: 1}(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_revertsWhilePaused() public {
        _fund(tokenA, AMOUNT_IN);
        vm.prank(guardian);
        router.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );
    }

    function test_bubblesTheSourcesRevertReason() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert(abi.encodeWithSelector(MockSource.Boom.selector, 42));
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), abi.encodeCall(MockSource.fail, ()));
    }

    function test_aRevertedSwapMovesNothing() public {
        _fund(tokenA, AMOUNT_IN);

        vm.expectRevert();
        vm.prank(user);
        router.swap(_params(address(tokenA), address(tokenB), AMOUNT_IN, OUT), abi.encodeCall(MockSource.fail, ()));

        assertEq(tokenA.balanceOf(user), AMOUNT_IN);
        assertEq(tokenA.balanceOf(feeRecipient), 0);
    }

    // --- nobody else's money ---------------------------------------------

    function test_onlyEverPullsFromTheCaller() public {
        // The victim has a standing approval on the Router. A caller with no
        // balance of their own cannot spend it: `swap` has no `from`.
        tokenA.mint(stranger, AMOUNT_IN);
        vm.prank(stranger);
        tokenA.approve(address(router), type(uint256).max);

        vm.expectRevert();
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
        );

        assertEq(tokenA.balanceOf(stranger), AMOUNT_IN);
    }

    function test_reenteringSwapFromTheSourceReverts() public {
        _fund(tokenA, 2 * AMOUNT_IN);

        bytes memory inner = abi.encodeCall(
            AgentOSRouter.swap,
            (
                _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
                _sourceCall(address(tokenA), _net(AMOUNT_IN), address(tokenB), OUT)
            )
        );

        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        vm.prank(user);
        router.swap(
            _params(address(tokenA), address(tokenB), AMOUNT_IN, OUT),
            abi.encodeCall(MockSource.reenter, (address(router), inner))
        );
    }

    function test_theRouterAcceptsNoStrayNative() public {
        vm.prank(user);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertFalse(ok);
    }
}
