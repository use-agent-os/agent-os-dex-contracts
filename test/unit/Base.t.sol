// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";
import {MockERC20, MockUSDT, MockWETH, FeeOnTransferToken} from "../mocks/MockTokens.sol";
import {MockSource, MockSpender} from "../mocks/MockSource.sol";

/// Shared deployment and helpers. Every unit test starts from a Router charging
/// 20 bps with one registered source, `MOCK`, that pulls its input directly.
abstract contract BaseTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 internal constant MOCK = "mock";
    uint16 internal constant FEE_BPS = 20;

    address internal owner = makeAddr("owner");
    address internal guardian = makeAddr("guardian");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal user = makeAddr("user");
    address internal recipient = makeAddr("recipient");
    address internal stranger = makeAddr("stranger");

    AgentOSRouter internal router;
    AgentOSExecutor internal executor;
    MockSource internal source;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    function setUp() public virtual {
        router = new AgentOSRouter(owner, feeRecipient, FEE_BPS);
        executor = router.executor();

        source = new MockSource(MockSpender(address(0)));
        tokenA = new MockERC20("AAA", 18);
        tokenB = new MockERC20("BBB", 6);

        vm.startPrank(owner);
        router.setGuardian(guardian);
        executor.addSource(MOCK, address(source), address(source), _mockSelectors());
        vm.stopPrank();

        vm.deal(address(source), 1_000 ether);
        vm.deal(user, 1_000 ether);
    }

    function _mockSelectors() internal pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](3);
        selectors[0] = MockSource.swap.selector;
        selectors[1] = MockSource.fail.selector;
        selectors[2] = MockSource.reenter.selector;
    }

    /// Net amount the Executor is handed for a gross `amountIn` at 20 bps.
    function _net(uint256 amountIn) internal pure returns (uint256) {
        return amountIn - (amountIn * FEE_BPS) / 10_000;
    }

    function _params(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        internal
        view
        returns (AgentOSRouter.SwapParams memory)
    {
        return AgentOSRouter.SwapParams({
            sourceId: MOCK,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: amountIn,
            minAmountOut: minAmountOut,
            recipient: recipient,
            deadline: block.timestamp + 300,
            quoteId: bytes32("quote")
        });
    }

    /// Calldata telling the mock to pull `pullAmount` and pay `outAmount` to the
    /// Executor — the address an aggregator is quoted to deliver to.
    function _sourceCall(address tokenIn, uint256 pullAmount, address tokenOut, uint256 outAmount)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(MockSource.swap, (tokenIn, pullAmount, tokenOut, outAmount, address(executor)));
    }

    /// Mints `amountIn` of `token` to the user and approves the Router for it.
    function _fund(MockERC20 token, uint256 amountIn) internal {
        token.mint(user, amountIn);
        vm.prank(user);
        token.approve(address(router), amountIn);
    }

    function _balance(address token, address account) internal view returns (uint256) {
        return token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }
}
