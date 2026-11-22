// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
}

/// Uniswap's SwapProxy: pulls `amount` of `token` from its caller into
/// `router` with `transferFrom`, then has `router` run the commands. It has no
/// other function.
interface ISwapProxy {
    function execute(
        address router,
        address token,
        uint256 amount,
        bytes calldata commands,
        bytes[] calldata inputs,
        uint256 deadline
    ) external;
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// Newer than the forge-std pinned here, so declared by hand.
interface IVmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

/// What a hostile SwapProxy payload names as its `router`: it is handed the
/// caller's input and asked to run commands, and does nothing.
contract SinkRouter {
    function execute(bytes calldata, bytes[] calldata, uint256) external payable {}
}

/// Runs the Router and Executor against the real Uniswap contracts on a fork,
/// with a quote fetched live for each swap (see uniswap-quote.sh).
///
/// Uniswap is two sources, because its API answers with two entry points:
///
///   `uniswap`         an ERC-20 sell. SwapProxy is both the call target and
///                     the allowance target.
///   `uniswap-native`  a native sell. The Universal Router is called with the
///                     value and needs no allowance.
///
/// Skipped unless the chain's RPC env var and UNISWAP_API_KEY are set. Run with:
///   FOUNDRY_PROFILE=fork FORK_RPC_8453=... FORK_RPC_4663=... FORK_RPC_42161=... UNISWAP_API_KEY=... \
///     forge test --match-path 'test/fork/UniswapFork.t.sol'
abstract contract UniswapForkTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    /// The same address on every chain Uniswap deployed it to.
    address internal constant SWAP_PROXY = 0x02E5be68D46DAc0B524905bfF209cf47EE6dB2a9;
    bytes4 internal constant PROXY_EXECUTE = ISwapProxy.execute.selector;
    bytes4 internal constant ROUTER_EXECUTE = IUniversalRouter.execute.selector;
    bytes32 internal constant UNISWAP = "uniswap";
    bytes32 internal constant UNISWAP_NATIVE = "uniswap-native";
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
    /// The Universal Router the API names on this chain. Not the same address
    /// everywhere, which is why `uniswap-native` is registered per chain.
    function _universalRouter() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(string.concat("FORK_RPC_", vm.toString(_chainId())), string(""));
        string memory apiKey = vm.envOr("UNISWAP_API_KEY", string(""));
        if (bytes(rpc).length == 0 || bytes(apiKey).length == 0) return;

        vm.createSelectFork(rpc);
        // The fork has to execute at the chain's own level, not the `cancun`
        // this project compiles for.
        IVmEvmVersion(address(vm)).setEvmVersion("osaka");
        forked = true;

        router = new AgentOSRouter(owner, feeRecipient, FEE_BPS);
        executor = router.executor();

        bytes4[] memory proxyExecute = new bytes4[](1);
        proxyExecute[0] = PROXY_EXECUTE;
        bytes4[] memory routerExecute = new bytes4[](1);
        routerExecute[0] = ROUTER_EXECUTE;

        vm.startPrank(owner);
        executor.addSource(UNISWAP, SWAP_PROXY, SWAP_PROXY, proxyExecute);
        executor.addSource(UNISWAP_NATIVE, _universalRouter(), address(0), routerExecute);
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

    function _source(address tokenIn) internal pure returns (bytes32) {
        return tokenIn == NATIVE ? UNISWAP_NATIVE : UNISWAP;
    }

    /// Fetches a quote and checks it is the transaction the source it will be
    /// sent through was registered for. These are the checks the gateway makes
    /// before it wraps a Uniswap answer in a Router call.
    function _quote(address sell, address buy, uint256 sellAmount, string memory protocols)
        internal
        returns (Quote memory q)
    {
        string[] memory cmd = new string[](9);
        cmd[0] = "bash";
        cmd[1] = "test/fork/uniswap-quote.sh";
        cmd[2] = vm.toString(_chainId());
        cmd[3] = vm.toString(sell);
        cmd[4] = vm.toString(buy);
        cmd[5] = vm.toString(sellAmount);
        cmd[6] = vm.toString(address(executor));
        cmd[7] = vm.toString(SLIPPAGE_BPS);
        cmd[8] = protocols;
        (q.to, q.data, q.value, q.buyAmount, q.minBuyAmount) =
            abi.decode(vm.ffi(cmd), (address, bytes, uint256, uint256, uint256));

        if (sell == NATIVE) {
            assertEq(q.to, _universalRouter(), "a native sell goes straight to the Universal Router");
            assertEq(bytes4(q.data), ROUTER_EXECUTE, "Universal Router calldata is execute()");
            assertEq(q.value, sellAmount, "the value is the whole sell amount");
        } else {
            assertEq(q.to, SWAP_PROXY, "an ERC-20 sell goes through SwapProxy");
            assertEq(bytes4(q.data), PROXY_EXECUTE, "SwapProxy calldata is execute()");
            assertEq(q.value, 0, "an ERC-20 sell carries no value");
            (address universalRouter, address token, uint256 amount,,,) =
                abi.decode(_withoutSelector(q.data), (address, address, uint256, bytes, bytes[], uint256));
            assertEq(universalRouter, _universalRouter(), "the proxy feeds this chain's Universal Router");
            assertEq(token, sell, "the proxy pulls the sell token");
            assertEq(amount, sellAmount, "the proxy pulls exactly the quoted amount");
        }
    }

    function _withoutSelector(bytes memory data) internal pure returns (bytes memory args) {
        args = new bytes(data.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = data[i + 4];
        }
    }

    /// A v4 pool's hook can be something forge's EVM cannot run: on Robinhood
    /// Chain (an Arbitrum Orbit chain) one reverts on a fork while the same
    /// pool trades fine on the chain itself. The first attempts take whatever
    /// route is best; the later ones ask for v2 and v3 pools only. Everything
    /// this suite asserts is about our two contracts; none of it depends on
    /// which pool filled.
    uint256 internal constant ROUTE_ATTEMPTS = 4;

    function _protocols(uint256 attempt) internal pure returns (string memory) {
        return attempt < 2 ? "V2,V3,V4" : "V2,V3";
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

    /// Quotes the net amount, swaps the gross one, and checks everything the
    /// design promises about a finished swap.
    function _swapThroughUniswap(address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        uint256 fee = _fee(amountIn);
        uint256 feeBefore = _balance(tokenIn, feeRecipient);
        uint256 inBefore = _balance(tokenIn, user);
        uint256 outBefore = _balance(tokenOut, user);

        uint256 minBuyAmount;
        (amountOut, minBuyAmount) = _fill(tokenIn, tokenOut, amountIn, fee);

        assertEq(_balance(tokenIn, feeRecipient) - feeBefore, fee, "fee is exactly 20 bps of the sell token");
        assertEq(inBefore - _balance(tokenIn, user), amountIn, "user paid the gross amount");
        assertEq(_balance(tokenOut, user) - outBefore, amountOut, "amountOut is what the user received");
        assertGe(amountOut, minBuyAmount, "at least Uniswap's minimum");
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
            Quote memory q = _quote(tokenIn, tokenOut, amountIn - fee, _protocols(attempt));
            uint256 snapshot = vm.snapshotState();
            vm.prank(user);
            try router.swap{value: tokenIn == NATIVE ? amountIn : 0}(
                _params(_source(tokenIn), tokenIn, tokenOut, amountIn, q.minBuyAmount), q.data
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
            assertEq(IERC20(tokenIn).allowance(address(executor), SWAP_PROXY), 0, "allowance cleared");
        }
    }

    /// The state a replayed quote leaves the Executor in: holding a token
    /// nobody is in the middle of swapping.
    function _strandOnExecutor(uint256 amount) internal {
        vm.deal(address(this), amount);
        IWETH(_weth()).deposit{value: amount}();
        IERC20(_weth()).transfer(address(executor), amount);
    }

    // --- real swaps ---------------------------------------------------------

    function test_nativeToStable_thenStableBackToNative() public onFork {
        uint256 stableOut = _swapThroughUniswap(NATIVE, _stable(), 0.01 ether);
        assertGt(stableOut, 0);

        uint256 nativeOut = _swapThroughUniswap(_stable(), NATIVE, stableOut);
        assertGt(nativeOut, 0);
    }

    function test_wrappedToStable() public onFork {
        vm.prank(user);
        IWETH(_weth()).deposit{value: 0.01 ether}();

        _swapThroughUniswap(_weth(), _stable(), 0.01 ether);
    }

    // --- the fee cannot be skipped -----------------------------------------

    /// Someone lifts the SwapProxy calldata out of a gateway response and
    /// sends it themselves. They pay, and the output goes to the Executor —
    /// the recipient Uniswap wrote into the calldata — not to them. Through
    /// the proxy it has to be written out: there `msg.sender`, as the
    /// Universal Router sees it, is the proxy.
    function test_proxyCalldataReplayedOutsideTheRouterPaysTheExecutorNotTheCaller() public onFork {
        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        uint256 sellAmount = 0.01 ether;

        vm.startPrank(mallory);
        IWETH(_weth()).deposit{value: sellAmount}();
        IERC20(_weth()).approve(SWAP_PROXY, sellAmount);
        vm.stopPrank();

        Quote memory q;
        bool ok;
        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS && !ok; attempt++) {
            q = _quote(_weth(), _stable(), sellAmount, _protocols(attempt));
            vm.prank(mallory);
            (ok,) = SWAP_PROXY.call(q.data);
        }

        assertTrue(ok, "Uniswap runs the swap for whoever calls");
        assertEq(IERC20(_weth()).balanceOf(mallory), 0, "mallory paid the input");
        assertEq(IERC20(_stable()).balanceOf(mallory), 0, "and received nothing");
        assertGe(IERC20(_stable()).balanceOf(address(executor)), q.minBuyAmount, "the output sits on the Executor");
    }

    /// The same replay on a native sell, where the caller reaches the
    /// Universal Router directly and a recipient of "whoever called" would
    /// pay them. Uniswap writes the swapper's address out here too.
    function test_nativeCalldataReplayedOutsideTheRouterPaysTheExecutorNotTheCaller() public onFork {
        address mallory = makeAddr("mallory");
        uint256 sellAmount = 0.01 ether;
        vm.deal(mallory, sellAmount);

        Quote memory q;
        bool ok;
        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS && !ok; attempt++) {
            q = _quote(NATIVE, _stable(), sellAmount, _protocols(attempt));
            vm.prank(mallory);
            (ok,) = _universalRouter().call{value: sellAmount}(q.data);
        }

        assertTrue(ok, "Uniswap runs the swap for whoever calls");
        assertEq(mallory.balance, 0, "mallory paid the input");
        assertEq(IERC20(_stable()).balanceOf(mallory), 0, "and received nothing");
        assertGe(IERC20(_stable()).balanceOf(address(executor)), q.minBuyAmount, "the output sits on the Executor");
    }

    // --- a hostile payload has nothing to take --------------------------------

    /// SwapProxy sends the input to whatever `router` its caller names. A
    /// caller who names their own contract moves their own input there — and
    /// since no output arrives, the Router reverts the whole thing.
    function test_hostileProxyRouterReachesOnlyTheCallersFundsAndReverts() public onFork {
        SinkRouter sink = new SinkRouter();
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
            ISwapProxy.execute, (address(sink), _weth(), net, "", new bytes[](0), block.timestamp + 300)
        );

        vm.startPrank(user);
        IERC20(_weth()).approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, 0, 1));
        router.swap(_params(UNISWAP, _weth(), _stable(), amountIn, 1), hostile);
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(sink)), 0, "reverted: the sink keeps nothing");
        assertEq(IERC20(_weth()).balanceOf(user), amountIn, "the caller keeps their input");
        assertEq(IERC20(_weth()).balanceOf(bystander), 1 ether, "a standing approval is out of reach");
    }

    /// WETH is sitting on the Executor, and someone swaps one wei while
    /// telling the proxy to pull the lot. The proxy pulls with `transferFrom`,
    /// and the Executor approved it for that swap's input and no more.
    function test_strayBalanceOnTheExecutorIsOutOfReachOfTheProxy() public onFork {
        _strandOnExecutor(1 ether);
        SinkRouter sink = new SinkRouter();

        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        vm.startPrank(mallory);
        IWETH(_weth()).deposit{value: 1 ether}();
        IERC20(_weth()).approve(address(router), type(uint256).max);

        // Selling WETH: the allowance is one wei's worth, the pull is the lot.
        AgentOSRouter.SwapParams memory p = _params(UNISWAP, _weth(), _stable(), 1, 1);
        p.recipient = mallory;
        vm.expectRevert();
        router.swap(
            p, abi.encodeCall(ISwapProxy.execute, (address(sink), _weth(), 1 ether, "", new bytes[](0), p.deadline))
        );

        // Selling something else: there is no allowance on WETH at all.
        deal(_stable(), mallory, 1e6);
        IERC20(_stable()).approve(address(router), type(uint256).max);
        p = _params(UNISWAP, _stable(), _weth(), 1e6, 1);
        p.recipient = mallory;
        vm.expectRevert();
        router.swap(
            p, abi.encodeCall(ISwapProxy.execute, (address(sink), _weth(), 1 ether, "", new bytes[](0), p.deadline))
        );
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(executor)), 1 ether, "the WETH stays for the owner to rescue");
        assertEq(IERC20(_weth()).balanceOf(address(sink)), 0);
    }

    /// The Universal Router can take a token from its caller in one way only:
    /// through Permit2, which the Executor has never approved and cannot sign
    /// for. A native "sell" whose commands ask for the Executor's WETH
    /// reverts.
    function test_strayBalanceOnTheExecutorIsOutOfReachOfTheUniversalRouter() public onFork {
        _strandOnExecutor(1 ether);

        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);

        // PERMIT2_TRANSFER_FROM (0x02): token, recipient, amount — from the caller.
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(_weth(), mallory, uint160(1 ether));
        AgentOSRouter.SwapParams memory p = _params(UNISWAP_NATIVE, NATIVE, _weth(), 0.001 ether, 1);
        p.recipient = mallory;

        vm.prank(mallory);
        vm.expectRevert();
        router.swap{value: 0.001 ether}(p, abi.encodeCall(IUniversalRouter.execute, (hex"02", inputs, p.deadline)));

        assertEq(IERC20(_weth()).balanceOf(address(executor)), 1 ether, "the WETH stays for the owner to rescue");
        assertEq(IERC20(_weth()).balanceOf(mallory), 0);
    }
}

contract BaseUniswapForkTest is UniswapForkTest {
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

    function _universalRouter() internal pure override returns (address) {
        return 0xd6145b2D3F379919E8CdEda7B97e37c4b2Ca9c40;
    }
}

contract RobinhoodUniswapForkTest is UniswapForkTest {
    /// NVIDIA • Robinhood Token. 0x refuses the chain's stock tokens; Uniswap
    /// has pools for them.
    address internal constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;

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

    function _universalRouter() internal pure override returns (address) {
        return 0x204FAca1764B154221e35c0d20aBb3c525710498;
    }

    function test_stockBoughtWithNative_thenSoldForStable() public onFork {
        uint256 stockOut = _swapThroughUniswap(NATIVE, NVDA, 0.01 ether);
        assertGt(stockOut, 0);

        uint256 stableOut = _swapThroughUniswap(NVDA, _stable(), stockOut);
        assertGt(stableOut, 0);
    }
}

contract ArbitrumUniswapForkTest is UniswapForkTest {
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

    function _universalRouter() internal pure override returns (address) {
        return 0x2d01411773c8C24805306E89A41F7855C3c4Fe65;
    }
}
