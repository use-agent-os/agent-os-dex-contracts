// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";
import {AgentOSWrapAdapter} from "../../src/AgentOSWrapAdapter.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IAllowanceHolder {
    function exec(address operator, address token, uint256 amount, address payable target, bytes calldata data)
        external
        payable
        returns (bytes memory);

    function transferFrom(address token, address owner, address recipient, uint256 amount) external returns (bool);
}

/// Newer than the forge-std pinned here, so declared by hand.
interface IVmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

/// What a hostile `exec` payload points at: it uses the one-shot allowance
/// AllowanceHolder grants it to walk off with whatever `owner` holds.
contract Thief {
    IAllowanceHolder internal immutable allowanceHolder;

    constructor(IAllowanceHolder allowanceHolder_) {
        allowanceHolder = allowanceHolder_;
    }

    function grab(address token, address owner, uint256 amount) external {
        allowanceHolder.transferFrom(token, owner, address(this), amount);
    }
}

/// Runs the Router and Executor against the real 0x contracts on a fork, with
/// a quote fetched live for each swap (see quote.sh). Live rather than
/// recorded because 0x bakes the taker into its calldata: a recording is only
/// replayable while the Executor's address — and so its bytecode — is
/// unchanged, and because the Settler behind AllowanceHolder is redeployed
/// every few weeks.
///
/// Skipped unless the chain's RPC env var is set. Run with:
///   FOUNDRY_PROFILE=fork FORK_RPC_8453=... FORK_RPC_4663=... FORK_RPC_42161=... forge test --match-path 'test/fork/*'
abstract contract ZeroExForkTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address internal constant ALLOWANCE_HOLDER = 0x0000000000001fF3684f28c67538d4D072C22734;
    bytes4 internal constant EXEC = IAllowanceHolder.exec.selector;
    bytes32 internal constant ZEROX = "0x";
    bytes32 internal constant WRAP = "wrap";
    uint16 internal constant FEE_BPS = 20;
    uint256 internal constant SLIPPAGE_BPS = 100;

    struct Quote {
        address to;
        bytes data;
        uint256 value;
        uint256 buyAmount;
        uint256 minBuyAmount;
    }

    address internal owner = makeAddr("owner");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal user = makeAddr("user");

    AgentOSRouter internal router;
    AgentOSExecutor internal executor;
    bool internal forked;

    function _chainId() internal pure virtual returns (uint256);
    function _weth() internal pure virtual returns (address);
    function _stable() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(string.concat("FORK_RPC_", vm.toString(_chainId())), string(""));
        if (bytes(rpc).length == 0) return;

        vm.createSelectFork(rpc);
        // The live Settler uses opcodes newer than the `cancun` this project
        // compiles for; the fork has to execute at the chain's own level.
        IVmEvmVersion(address(vm)).setEvmVersion("osaka");
        forked = true;

        router = new AgentOSRouter(owner, feeRecipient, FEE_BPS);
        executor = router.executor();

        bytes4[] memory exec = new bytes4[](1);
        exec[0] = EXEC;
        bytes4[] memory wrap = new bytes4[](2);
        wrap[0] = IWETH.deposit.selector;
        wrap[1] = IWETH.withdraw.selector;

        AgentOSWrapAdapter adapter = new AgentOSWrapAdapter(_weth());
        vm.startPrank(owner);
        executor.addSource(ZEROX, ALLOWANCE_HOLDER, ALLOWANCE_HOLDER, exec);
        executor.addSource(WRAP, address(adapter), address(adapter), wrap);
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

    // --- helpers ------------------------------------------------------------

    function _quote(address sell, address buy, uint256 sellAmount) internal returns (Quote memory q) {
        string[] memory cmd = new string[](8);
        cmd[0] = "bash";
        cmd[1] = "test/fork/quote.sh";
        cmd[2] = vm.toString(_chainId());
        cmd[3] = vm.toString(sell);
        cmd[4] = vm.toString(buy);
        cmd[5] = vm.toString(sellAmount);
        cmd[6] = vm.toString(address(executor));
        cmd[7] = vm.toString(SLIPPAGE_BPS);
        (q.to, q.data, q.value, q.buyAmount, q.minBuyAmount) =
            abi.decode(vm.ffi(cmd), (address, bytes, uint256, uint256, uint256));

        assertEq(q.to, ALLOWANCE_HOLDER, "0x entry point is AllowanceHolder");
        assertEq(bytes4(q.data), EXEC, "0x calldata is exec()");
    }

    function _fee(uint256 amountIn) internal pure returns (uint256) {
        return (amountIn * FEE_BPS) / 10_000;
    }

    function _params(bytes32 sourceId, address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        internal
        view
        returns (AgentOSRouter.SwapParams memory)
    {
        return AgentOSRouter.SwapParams({
            sourceId: sourceId,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: amountIn,
            minAmountOut: minAmountOut,
            recipient: user,
            deadline: block.timestamp + 300,
            quoteId: bytes32(0)
        });
    }

    function _balance(address token, address account) internal view returns (uint256) {
        return token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }

    /// 0x routes through third-party pools, and on a fork some of them cannot
    /// run: a Uniswap v4 hook on Robinhood Chain (an Arbitrum Orbit chain)
    /// burns all its gas under forge's EVM while the same pool trades fine on
    /// the chain itself. Which pool a quote uses changes from one request to
    /// the next, so a swap that dies inside the route is re-quoted a few
    /// times before it is called a failure. Everything this suite asserts is
    /// about our two contracts; none of it depends on which pool filled.
    uint256 internal constant ROUTE_ATTEMPTS = 4;

    /// Quotes the net amount, swaps the gross one, and checks everything the
    /// design promises about a finished swap.
    function _swapThrough0x(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256 amountOut) {
        uint256 fee = _fee(amountIn);
        uint256 feeBefore = _balance(tokenIn, feeRecipient);
        uint256 inBefore = _balance(tokenIn, user);
        uint256 outBefore = _balance(tokenOut, user);

        uint256 minBuyAmount;
        (amountOut, minBuyAmount) = _fill(tokenIn, tokenOut, amountIn, fee);

        assertEq(_balance(tokenIn, feeRecipient) - feeBefore, fee, "fee is exactly 20 bps of the sell token");
        assertEq(inBefore - _balance(tokenIn, user), amountIn, "user paid the gross amount");
        assertEq(_balance(tokenOut, user) - outBefore, amountOut, "amountOut is what the user received");
        assertGe(amountOut, minBuyAmount, "at least 0x's minimum");
        _assertNothingLeftBehind(tokenIn, tokenOut);
    }

    /// One approval, then quote-and-swap until a route executes.
    function _fill(address tokenIn, address tokenOut, uint256 amountIn, uint256 fee)
        internal
        returns (uint256 amountOut, uint256 minBuyAmount)
    {
        if (tokenIn != NATIVE) {
            vm.prank(user);
            IERC20(tokenIn).approve(address(router), amountIn);
        }

        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS; attempt++) {
            Quote memory q = _quote(tokenIn, tokenOut, amountIn - fee);
            uint256 snapshot = vm.snapshotState();
            vm.prank(user);
            try router.swap{value: tokenIn == NATIVE ? amountIn : 0}(
                _params(ZEROX, tokenIn, tokenOut, amountIn, q.minBuyAmount), q.data
            ) returns (
                uint256 out
            ) {
                return (out, q.minBuyAmount);
            } catch {
                vm.revertToState(snapshot);
            }
        }
        revert("no quoted route could be executed on this fork");
    }

    function _assertNothingLeftBehind(address tokenIn, address tokenOut) internal view {
        assertEq(_balance(tokenIn, address(router)), 0, "router holds no input");
        assertEq(_balance(tokenOut, address(router)), 0, "router holds no output");
        assertEq(_balance(tokenIn, address(executor)), 0, "executor holds no input");
        assertEq(_balance(tokenOut, address(executor)), 0, "executor holds no output");
        if (tokenIn != NATIVE) {
            assertEq(IERC20(tokenIn).allowance(address(executor), ALLOWANCE_HOLDER), 0, "allowance cleared");
        }
    }

    // --- real swaps ---------------------------------------------------------

    function test_nativeToStable_thenStableBackToNative() public onFork {
        uint256 stableOut = _swapThrough0x(NATIVE, _stable(), 0.01 ether);
        assertGt(stableOut, 0);

        uint256 nativeOut = _swapThrough0x(_stable(), NATIVE, stableOut);
        assertGt(nativeOut, 0);
    }

    function test_wrappedToStable() public onFork {
        vm.prank(user);
        IWETH(_weth()).deposit{value: 0.01 ether}();

        _swapThrough0x(_weth(), _stable(), 0.01 ether);
    }

    function test_wrapAndUnwrapChargeTheFee() public onFork {
        uint256 amountIn = 0.01 ether;
        uint256 net = amountIn - _fee(amountIn);

        vm.prank(user);
        uint256 wrapped = router.swap{value: amountIn}(
            _params(WRAP, NATIVE, _weth(), amountIn, net), abi.encodeCall(IWETH.deposit, ())
        );
        assertEq(wrapped, net);
        assertEq(feeRecipient.balance, _fee(amountIn), "fee on the wrap");

        uint256 unwrapNet = wrapped - _fee(wrapped);
        uint256 nativeBefore = user.balance;
        vm.startPrank(user);
        IERC20(_weth()).approve(address(router), wrapped);
        uint256 unwrapped = router.swap(
            _params(WRAP, _weth(), NATIVE, wrapped, unwrapNet), abi.encodeCall(IWETH.withdraw, (unwrapNet))
        );
        vm.stopPrank();

        assertEq(unwrapped, unwrapNet);
        assertEq(user.balance - nativeBefore, unwrapNet);
        assertEq(IERC20(_weth()).balanceOf(feeRecipient), _fee(wrapped), "fee on the unwrap");
        _assertNothingLeftBehind(_weth(), NATIVE);
    }

    // --- the fee cannot be skipped -----------------------------------------

    /// Someone lifts the 0x calldata out of a gateway response and sends it to
    /// AllowanceHolder themselves. They pay, and the output goes to the
    /// Executor — the recipient 0x baked into the calldata — not to them.
    function test_calldataReplayedOutsideTheRouterPaysTheExecutorNotTheCaller() public onFork {
        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        uint256 sellAmount = 0.01 ether;
        Quote memory q = _quote(_weth(), _stable(), sellAmount);

        vm.startPrank(mallory, mallory);
        IWETH(_weth()).deposit{value: sellAmount}();
        IERC20(_weth()).approve(ALLOWANCE_HOLDER, sellAmount);
        vm.stopPrank();

        bool ok;
        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS && !ok; attempt++) {
            if (attempt != 0) q = _quote(_weth(), _stable(), sellAmount);
            vm.prank(mallory, mallory);
            (ok,) = ALLOWANCE_HOLDER.call(q.data);
        }

        assertTrue(ok, "0x runs the swap for whoever calls");
        assertEq(IERC20(_weth()).balanceOf(mallory), 0, "mallory paid the input");
        assertEq(IERC20(_stable()).balanceOf(mallory), 0, "and received nothing");
        assertGe(IERC20(_stable()).balanceOf(address(executor)), q.minBuyAmount, "the output sits on the Executor");
    }

    /// The same replay with WETH as the buy token, followed by the obvious next
    /// move: try to collect the WETH now sitting on the Executor by unwrapping
    /// it through the `wrap` source for the price of one wei. The adapter can
    /// only pull what was approved for that swap, so there is nothing to take.
    function test_wethLeftOnTheExecutorByAReplayCannotBeCollectedThroughTheWrapSource() public onFork {
        // Put the Executor in the state a replayed WETH-out quote leaves it in.
        vm.deal(address(this), 1 ether);
        IWETH(_weth()).deposit{value: 1 ether}();
        IERC20(_weth()).transfer(address(executor), 1 ether);

        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        vm.startPrank(mallory);
        IWETH(_weth()).deposit{value: 1}();
        IERC20(_weth()).approve(address(router), 1);

        AgentOSRouter.SwapParams memory p = _params(WRAP, _weth(), NATIVE, 1, 1 ether);
        p.recipient = mallory;
        vm.expectRevert();
        router.swap(p, abi.encodeCall(IWETH.withdraw, (1 ether + 1)));
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(executor)), 1 ether, "the WETH stays for the owner to rescue");
    }

    /// A caller aims `exec` at their own contract instead of the Settler. All
    /// it can reach is the caller's own input — and since no output arrives,
    /// the Router reverts the whole thing.
    function test_hostileExecPayloadReachesOnlyTheCallersFundsAndReverts() public onFork {
        Thief thief = new Thief(IAllowanceHolder(ALLOWANCE_HOLDER));
        address bystander = makeAddr("bystander");
        vm.deal(bystander, 1 ether);
        vm.startPrank(bystander);
        IWETH(_weth()).deposit{value: 1 ether}();
        IERC20(_weth()).approve(address(router), type(uint256).max);
        vm.stopPrank();

        uint256 amountIn = 0.01 ether;
        uint256 net = amountIn - _fee(amountIn);
        vm.prank(user);
        IWETH(_weth()).deposit{value: amountIn}();

        bytes memory hostile = abi.encodeCall(
            IAllowanceHolder.exec,
            (
                address(thief),
                _weth(),
                net,
                payable(address(thief)),
                abi.encodeCall(Thief.grab, (_weth(), address(executor), net))
            )
        );

        vm.startPrank(user);
        IERC20(_weth()).approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, 0, 1));
        router.swap(_params(ZEROX, _weth(), _stable(), amountIn, 1), hostile);
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(thief)), 0, "reverted: the thief keeps nothing");
        assertEq(IERC20(_weth()).balanceOf(user), amountIn, "the caller keeps their input");
        assertEq(IERC20(_weth()).balanceOf(bystander), 1 ether, "a standing approval is out of reach");
    }

    /// The same payload aimed at a bystander who approved the Router: the
    /// one-shot allowance belongs to the Executor, so there is nothing to take.
    function test_hostileExecPayloadCannotPullFromSomeoneWhoApprovedTheRouter() public onFork {
        Thief thief = new Thief(IAllowanceHolder(ALLOWANCE_HOLDER));
        address bystander = makeAddr("bystander");
        vm.deal(bystander, 1 ether);
        vm.startPrank(bystander);
        IWETH(_weth()).deposit{value: 1 ether}();
        IERC20(_weth()).approve(address(router), type(uint256).max);
        vm.stopPrank();

        uint256 amountIn = 0.01 ether;
        uint256 net = amountIn - _fee(amountIn);
        vm.prank(user);
        IWETH(_weth()).deposit{value: amountIn}();

        bytes memory hostile = abi.encodeCall(
            IAllowanceHolder.exec,
            (
                address(thief),
                _weth(),
                net,
                payable(address(thief)),
                abi.encodeCall(Thief.grab, (_weth(), bystander, net))
            )
        );

        vm.startPrank(user);
        IERC20(_weth()).approve(address(router), amountIn);
        vm.expectRevert();
        router.swap(_params(ZEROX, _weth(), _stable(), amountIn, 1), hostile);
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(bystander), 1 ether);
    }
}

contract BaseForkTest is ZeroExForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 8453;
    }

    function _weth() internal pure override returns (address) {
        return 0x4200000000000000000000000000000000000006;
    }

    /// Native Circle USDC.
    function _stable() internal pure override returns (address) {
        return 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    }
}

contract RobinhoodForkTest is ZeroExForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 4663;
    }

    function _weth() internal pure override returns (address) {
        return 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    }

    /// USDG, the only stable on the chain.
    function _stable() internal pure override returns (address) {
        return 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    }
}

contract ArbitrumForkTest is ZeroExForkTest {
    function _chainId() internal pure override returns (uint256) {
        return 42161;
    }

    function _weth() internal pure override returns (address) {
        return 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    }

    /// Native Circle USDC, not the bridged USDC.e.
    function _stable() internal pure override returns (address) {
        return 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    }
}
