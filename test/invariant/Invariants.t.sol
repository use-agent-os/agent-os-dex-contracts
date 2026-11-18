// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";
import {MockERC20} from "../mocks/MockTokens.sol";
import {MockSource, MockSpender} from "../mocks/MockSource.sol";

/// Drives the system the way the outside world can: swaps of every token
/// shape, partial fills, donations to the Executor, and the owner moving the
/// fee. It keeps its own ledger of what should have happened.
contract Handler is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 internal constant MOCK = "mock";

    AgentOSRouter public router;
    AgentOSExecutor public executor;
    MockSource public source;
    address[3] public tokens;
    address public owner;
    address public feeRecipient;
    address public swapper = makeAddr("swapper");
    address public payee = makeAddr("payee");

    /// token => total fee the fee recipient should hold.
    mapping(address => uint256) public expectedFees;
    /// token => total donated straight to the Executor.
    mapping(address => uint256) public donated;
    uint256 public swaps;

    constructor(
        AgentOSRouter router_,
        MockSource source_,
        MockERC20 tokenA,
        MockERC20 tokenB,
        address owner_,
        address feeRecipient_
    ) {
        router = router_;
        executor = router_.executor();
        source = source_;
        tokens = [address(tokenA), address(tokenB), NATIVE];
        owner = owner_;
        feeRecipient = feeRecipient_;
    }

    function swap(uint256 inSeed, uint256 outSeed, uint256 amountIn, uint256 pullBps, uint256 outAmount) external {
        address tokenIn = tokens[inSeed % 3];
        address tokenOut = tokens[outSeed % 3];
        if (tokenIn == tokenOut) tokenOut = tokens[(outSeed + 1) % 3];

        amountIn = bound(amountIn, 1, 1e24);
        outAmount = bound(outAmount, 1, 1e24);
        uint256 fee = (amountIn * router.feeBps()) / 10_000;
        // The source takes anywhere from nothing to all of the net amount.
        uint256 pull = ((amountIn - fee) * bound(pullBps, 0, 10_000)) / 10_000;

        AgentOSRouter.SwapParams memory p = AgentOSRouter.SwapParams({
            sourceId: MOCK,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: amountIn,
            minAmountOut: outAmount,
            recipient: payee,
            deadline: block.timestamp,
            quoteId: bytes32(swaps)
        });
        bytes memory data = abi.encodeCall(MockSource.swap, (tokenIn, pull, tokenOut, outAmount, address(executor)));

        uint256 value;
        if (tokenIn == NATIVE) {
            vm.deal(swapper, swapper.balance + amountIn);
            value = amountIn;
        } else {
            MockERC20(tokenIn).mint(swapper, amountIn);
            vm.prank(swapper);
            IERC20(tokenIn).approve(address(router), amountIn);
        }
        if (tokenOut == NATIVE) vm.deal(address(source), address(source).balance + outAmount);

        vm.prank(swapper);
        router.swap{value: value}(p, data);

        expectedFees[tokenIn] += fee;
        swaps++;
    }

    function donate(uint256 tokenSeed, uint256 amount) external {
        address token = tokens[tokenSeed % 3];
        amount = bound(amount, 1, 1e24);
        if (token == NATIVE) {
            vm.deal(address(this), amount);
            (bool ok,) = address(executor).call{value: amount}("");
            require(ok);
        } else {
            MockERC20(token).mint(address(executor), amount);
        }
        donated[token] += amount;
    }

    function setFee(uint16 bps) external {
        vm.prank(owner);
        router.setFee(uint16(bound(bps, 0, 100)));
    }
}

contract InvariantsTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    /// Holds a balance and an unlimited approval on the Router, and never acts.
    address internal bystander = makeAddr("bystander");

    AgentOSRouter internal router;
    AgentOSExecutor internal executor;
    MockSource internal source;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    Handler internal handler;

    function setUp() public {
        router = new AgentOSRouter(owner, feeRecipient, 20);
        executor = router.executor();
        source = new MockSource(MockSpender(address(0)));
        tokenA = new MockERC20("AAA", 18);
        tokenB = new MockERC20("BBB", 6);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = MockSource.swap.selector;
        vm.prank(owner);
        executor.addSource("mock", address(source), address(source), selectors);

        tokenA.mint(bystander, 1_000 ether);
        tokenB.mint(bystander, 1_000e6);
        vm.startPrank(bystander);
        tokenA.approve(address(router), type(uint256).max);
        tokenB.approve(address(router), type(uint256).max);
        vm.stopPrank();

        handler = new Handler(router, source, tokenA, tokenB, owner, feeRecipient);
        targetContract(address(handler));
    }

    function _balance(address token, address account) internal view returns (uint256) {
        return token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }

    /// The Router is a pass-through: it never ends a call holding anything.
    function invariant_routerHoldsNothing() public view {
        assertEq(tokenA.balanceOf(address(router)), 0);
        assertEq(tokenB.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);
    }

    /// Every allowance the Executor grants is gone by the time `execute` returns.
    function invariant_executorLeavesNoAllowance() public view {
        assertEq(tokenA.allowance(address(executor), address(source)), 0);
        assertEq(tokenB.allowance(address(executor), address(source)), 0);
    }

    /// The Executor holds exactly what was donated to it: no swap leaves
    /// anything behind, and no swap walks off with a donation.
    function invariant_executorHoldsOnlyDonations() public view {
        assertEq(tokenA.balanceOf(address(executor)), handler.donated(address(tokenA)));
        assertEq(tokenB.balanceOf(address(executor)), handler.donated(address(tokenB)));
        assertEq(address(executor).balance, handler.donated(NATIVE));
    }

    /// A standing approval on the Router is spendable by its owner alone.
    function invariant_bystanderIsUntouched() public view {
        assertEq(tokenA.balanceOf(bystander), 1_000 ether);
        assertEq(tokenB.balanceOf(bystander), 1_000e6);
        assertEq(tokenA.allowance(bystander, address(router)), type(uint256).max);
        assertEq(tokenB.allowance(bystander, address(router)), type(uint256).max);
    }

    /// The fee recipient has received floor(amountIn * feeBps / 10000) of the
    /// sell token for every swap, and nothing else.
    function invariant_feesAreExact() public view {
        assertEq(tokenA.balanceOf(feeRecipient), handler.expectedFees(address(tokenA)));
        assertEq(tokenB.balanceOf(feeRecipient), handler.expectedFees(address(tokenB)));
        assertEq(feeRecipient.balance, handler.expectedFees(NATIVE));
    }

    function invariant_feeNeverExceedsTheCap() public view {
        assertLe(router.feeBps(), router.MAX_FEE_BPS());
    }

    /// Guards against the campaign passing only because every swap reverted.
    function invariant_handlerActuallySwaps() public {
        handler.swap(0, 1, 1 ether, 10_000, 1);
        assertGt(handler.swaps(), 0);
    }
}
