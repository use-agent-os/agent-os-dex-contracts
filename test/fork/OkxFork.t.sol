// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {AgentOSRouter} from "../../src/AgentOSRouter.sol";
import {AgentOSExecutor} from "../../src/AgentOSExecutor.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
}

/// The two entry points of OKX's DexRouter that its API answers with today.
/// Both run the same route; they differ in who is paid.
interface IOkxDexRouter {
    /// `fromToken` is the sell token's address in the low 160 bits, the native
    /// coin as `0xEeee…EEeE`.
    struct BaseRequest {
        uint256 fromToken;
        address toToken;
        uint256 fromTokenAmount;
        uint256 minReturnAmount;
        uint256 deadLine;
    }

    /// One node of the route: every edge leaving it sends `fromToken` to
    /// `assetTo[i]` and has `mixAdapters[i]` trade it.
    struct RouterPath {
        address[] mixAdapters;
        address[] assetTo;
        uint256[] rawData;
        bytes[] extraData;
        uint256 fromToken;
    }

    /// Pays `receiver`, which is written into the calldata. What the API
    /// returns when it is given `swapReceiverAddress`.
    function dagSwapTo(uint256 orderId, address receiver, BaseRequest calldata baseRequest, RouterPath[] calldata paths)
        external
        payable
        returns (uint256 returnAmount);

    /// Pays `msg.sender`. What the API returns without a receiver. Never
    /// registered: calldata lifted out of a gateway response would pay whoever
    /// sent it.
    function dagSwapByOrderId(uint256 orderId, BaseRequest calldata baseRequest, RouterPath[] calldata paths)
        external
        payable
        returns (uint256 returnAmount);
}

/// Newer than the forge-std pinned here, so declared by hand.
interface IVmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

/// What a hostile route names as its adapter and as the place the input goes:
/// it is handed the caller's input and asked to trade it, and does nothing.
contract SinkAdapter {
    function sellBase(address, address, bytes calldata) external {}
    function sellQuote(address, address, bytes calldata) external {}
}

/// Runs the Router and Executor against the real OKX DexRouter on a fork, with
/// a swap fetched live for each one (see okx-quote.sh).
///
/// OKX is one source per chain, `okx`:
///
///   callTo     the chain's DexRouter.
///   approveTo  the chain's TokenApprove, which is the contract that pulls the
///              input. It is not the router.
///   selector   `dagSwapTo` and nothing else.
///
/// Skipped unless the chain's RPC env var and the three OKX credentials are
/// set. Run with:
///   FOUNDRY_PROFILE=fork FORK_RPC_8453=... FORK_RPC_4663=... FORK_RPC_42161=... \
///     OKX_API_KEY=... OKX_API_SECRET=... OKX_API_PASSPHRASE=... \
///     forge test --match-path 'test/fork/OkxFork.t.sol'
abstract contract OkxForkTest is Test {
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes4 internal constant DAG_SWAP_TO = IOkxDexRouter.dagSwapTo.selector;
    bytes4 internal constant DAG_SWAP_BY_ORDER_ID = IOkxDexRouter.dagSwapByOrderId.selector;
    bytes32 internal constant OKX = "okx";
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
    /// OKX's DexRouter on this chain. Not the same address everywhere, and not
    /// upgradeable: when OKX ships a new router it is a new address.
    function _okxRouter() internal pure virtual returns (address);
    /// OKX's TokenApprove on this chain: the allowance target.
    function _okxApprove() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(string.concat("FORK_RPC_", vm.toString(_chainId())), string(""));
        if (
            bytes(rpc).length == 0 || bytes(vm.envOr("OKX_API_KEY", string(""))).length == 0
                || bytes(vm.envOr("OKX_API_SECRET", string(""))).length == 0
                || bytes(vm.envOr("OKX_API_PASSPHRASE", string(""))).length == 0
        ) return;

        vm.createSelectFork(rpc);
        // The fork has to execute at the chain's own level, not the `cancun`
        // this project compiles for.
        IVmEvmVersion(address(vm)).setEvmVersion("osaka");
        forked = true;

        router = new AgentOSRouter(owner, feeRecipient, FEE_BPS);
        executor = router.executor();

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = DAG_SWAP_TO;

        vm.prank(owner);
        executor.addSource(OKX, _okxRouter(), _okxApprove(), selectors);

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

    /// Fetches a swap and checks it is the transaction the `okx` source was
    /// registered for. These are the checks the gateway makes before it wraps
    /// an OKX answer in a Router call.
    function _quote(address sell, address buy, uint256 sellAmount, string memory extra)
        internal
        returns (Quote memory q)
    {
        string[] memory cmd = new string[](9);
        cmd[0] = "bash";
        cmd[1] = "test/fork/okx-quote.sh";
        cmd[2] = vm.toString(_chainId());
        cmd[3] = vm.toString(sell);
        cmd[4] = vm.toString(buy);
        cmd[5] = vm.toString(sellAmount);
        cmd[6] = vm.toString(address(executor));
        cmd[7] = vm.toString(SLIPPAGE_BPS);
        cmd[8] = extra;
        (q.to, q.data, q.value, q.buyAmount, q.minBuyAmount) =
            abi.decode(vm.ffi(cmd), (address, bytes, uint256, uint256, uint256));

        assertEq(q.to, _okxRouter(), "the swap is aimed at this chain's DexRouter");
        assertEq(bytes4(q.data), DAG_SWAP_TO, "the calldata is dagSwapTo, which names its payee");
        assertEq(q.value, sell == NATIVE ? sellAmount : 0, "the value is the sell amount on a native sell only");

        // (orderId, receiver, BaseRequest, offset of paths): seven static words.
        (, address receiver, IOkxDexRouter.BaseRequest memory base) =
            abi.decode(_withoutSelector(q.data, 7 * 32), (uint256, address, IOkxDexRouter.BaseRequest));
        assertEq(receiver, address(executor), "the calldata pays the Executor");
        assertEq(address(uint160(base.fromToken)), sell, "the route sells the sell token");
        assertEq(base.toToken, buy, "the route buys the buy token");
        assertEq(base.fromTokenAmount, sellAmount, "the route spends exactly the quoted amount");
        assertEq(base.minReturnAmount, q.minBuyAmount, "the calldata enforces the minimum the API reports");
    }

    function _withoutSelector(bytes memory data, uint256 length) internal pure returns (bytes memory args) {
        args = new bytes(length);
        for (uint256 i = 0; i < length; i++) {
            args[i] = data[i + 4];
        }
    }

    /// OKX routes through market makers' own pools as well as public ones, and
    /// some of those price from state a fork does not have. The first attempts
    /// take whatever route is best; the later ones leave the RFQ makers out.
    /// Everything this suite asserts is about our two contracts; none of it
    /// depends on which pool filled.
    uint256 internal constant ROUTE_ATTEMPTS = 4;

    function _extra(uint256 attempt) internal pure returns (string memory) {
        return attempt < 2 ? "" : "disableRFQ=true";
    }

    function _fee(uint256 amountIn) internal pure returns (uint256) {
        return (amountIn * FEE_BPS) / 10_000;
    }

    function _params(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut)
        internal
        view
        returns (AgentOSRouter.SwapParams memory)
    {
        return AgentOSRouter.SwapParams({
            sourceId: OKX,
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
    function _swapThroughOkx(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256 amountOut) {
        uint256 fee = _fee(amountIn);
        uint256 feeBefore = _balance(tokenIn, feeRecipient);
        uint256 inBefore = _balance(tokenIn, user);
        uint256 outBefore = _balance(tokenOut, user);

        uint256 minBuyAmount;
        (amountOut, minBuyAmount) = _fill(tokenIn, tokenOut, amountIn, fee);

        assertEq(_balance(tokenIn, feeRecipient) - feeBefore, fee, "fee is exactly 20 bps of the sell token");
        assertEq(inBefore - _balance(tokenIn, user), amountIn, "user paid the gross amount");
        assertEq(_balance(tokenOut, user) - outBefore, amountOut, "amountOut is what the user received");
        assertGe(amountOut, minBuyAmount, "at least OKX's minimum");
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
            Quote memory q = _quote(tokenIn, tokenOut, amountIn - fee, _extra(attempt));
            uint256 snapshot = vm.snapshotState();
            vm.prank(user);
            try router.swap{value: tokenIn == NATIVE ? amountIn : 0}(
                _params(tokenIn, tokenOut, amountIn, q.minBuyAmount), q.data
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
            assertEq(IERC20(tokenIn).allowance(address(executor), _okxApprove()), 0, "allowance cleared");
        }
    }

    /// The state a replayed quote leaves the Executor in: holding a token
    /// nobody is in the middle of swapping.
    function _strandOnExecutor(uint256 amount) internal {
        vm.deal(address(this), amount);
        IWETH(_weth()).deposit{value: amount}();
        IERC20(_weth()).transfer(address(executor), amount);
    }

    /// `dagSwapTo` calldata for a one-edge route that sends `amount` of
    /// `token` to `sink` and has it "trade" for `toToken`. No minimum, so OKX
    /// itself has no objection to receiving nothing back.
    function _sinkRoute(SinkAdapter sink, address token, address toToken, uint256 amount, address receiver)
        internal
        view
        returns (bytes memory)
    {
        IOkxDexRouter.RouterPath[] memory paths = new IOkxDexRouter.RouterPath[](1);
        paths[0].mixAdapters = new address[](1);
        paths[0].mixAdapters[0] = address(sink);
        paths[0].assetTo = new address[](1);
        paths[0].assetTo[0] = address(sink);
        paths[0].rawData = new uint256[](1);
        // From node 0 to node 1 (the end), the whole weight, "pool" = the sink.
        paths[0].rawData[0] = (uint256(1) << 176) | (uint256(10_000) << 160) | uint256(uint160(address(sink)));
        paths[0].extraData = new bytes[](1);
        paths[0].fromToken = uint256(uint160(token));

        return abi.encodeCall(
            IOkxDexRouter.dagSwapTo,
            (
                0,
                receiver,
                IOkxDexRouter.BaseRequest({
                    fromToken: uint256(uint160(token)),
                    toToken: toToken,
                    fromTokenAmount: amount,
                    minReturnAmount: 0,
                    deadLine: block.timestamp + 300
                }),
                paths
            )
        );
    }

    // --- real swaps ---------------------------------------------------------

    function test_nativeToStable_thenStableBackToNative() public onFork {
        uint256 stableOut = _swapThroughOkx(NATIVE, _stable(), 0.01 ether);
        assertGt(stableOut, 0);

        uint256 nativeOut = _swapThroughOkx(_stable(), NATIVE, stableOut);
        assertGt(nativeOut, 0);
    }

    function test_wrappedToStable() public onFork {
        vm.prank(user);
        IWETH(_weth()).deposit{value: 0.01 ether}();

        _swapThroughOkx(_weth(), _stable(), 0.01 ether);
    }

    // --- the fee cannot be skipped -----------------------------------------

    /// Someone lifts the calldata out of a gateway response and sends it to
    /// OKX themselves. Either OKX refuses a caller the swap was not built for,
    /// or they pay and the output goes to the Executor — the receiver written
    /// into the calldata — not to them.
    function test_calldataReplayedOutsideTheRouterNeverPaysTheCaller() public onFork {
        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        uint256 sellAmount = 0.01 ether;

        vm.startPrank(mallory);
        IWETH(_weth()).deposit{value: sellAmount}();
        IERC20(_weth()).approve(_okxApprove(), sellAmount);
        vm.stopPrank();

        Quote memory q;
        bool ok;
        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS && !ok; attempt++) {
            q = _quote(_weth(), _stable(), sellAmount, _extra(attempt));
            vm.prank(mallory);
            (ok,) = _okxRouter().call(q.data);
        }

        assertEq(IERC20(_stable()).balanceOf(mallory), 0, "mallory received nothing");
        if (ok) {
            assertEq(IERC20(_weth()).balanceOf(mallory), 0, "mallory paid the input");
            assertGe(IERC20(_stable()).balanceOf(address(executor)), q.minBuyAmount, "the output sits on the Executor");
        }
    }

    /// The same replay on a native sell.
    function test_nativeCalldataReplayedOutsideTheRouterNeverPaysTheCaller() public onFork {
        address mallory = makeAddr("mallory");
        uint256 sellAmount = 0.01 ether;
        vm.deal(mallory, sellAmount);

        Quote memory q;
        bool ok;
        for (uint256 attempt = 0; attempt < ROUTE_ATTEMPTS && !ok; attempt++) {
            q = _quote(NATIVE, _stable(), sellAmount, _extra(attempt));
            vm.prank(mallory);
            (ok,) = _okxRouter().call{value: sellAmount}(q.data);
        }

        assertEq(IERC20(_stable()).balanceOf(mallory), 0, "mallory received nothing");
        if (ok) {
            assertEq(mallory.balance, 0, "mallory paid the input");
            assertGe(IERC20(_stable()).balanceOf(address(executor)), q.minBuyAmount, "the output sits on the Executor");
        }
    }

    /// The entry point that pays `msg.sender` is the one OKX answers with when
    /// no receiver is asked for. It is not registered, so the Executor will
    /// not run it however it reached the Router.
    function test_theEntryPointThatPaysItsCallerIsRefused() public onFork {
        uint256 amountIn = 0.01 ether;
        IOkxDexRouter.RouterPath[] memory paths = new IOkxDexRouter.RouterPath[](0);
        bytes memory byOrderId = abi.encodeCall(
            IOkxDexRouter.dagSwapByOrderId,
            (
                0,
                IOkxDexRouter.BaseRequest({
                    fromToken: uint256(uint160(NATIVE)),
                    toToken: _stable(),
                    fromTokenAmount: amountIn - _fee(amountIn),
                    minReturnAmount: 1,
                    deadLine: block.timestamp + 300
                }),
                paths
            )
        );

        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(AgentOSExecutor.SelectorNotAllowed.selector, DAG_SWAP_BY_ORDER_ID));
        router.swap{value: amountIn}(_params(NATIVE, _stable(), amountIn, 1), byOrderId);
    }

    // --- a hostile payload has nothing to take --------------------------------

    /// OKX sends the input wherever the route says. A caller who writes their
    /// own route moves their own input there — and since no output arrives,
    /// the Router reverts the whole thing.
    function test_hostileRouteReachesOnlyTheCallersFundsAndReverts() public onFork {
        SinkAdapter sink = new SinkAdapter();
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

        bytes memory hostile = _sinkRoute(sink, _weth(), _stable(), net, user);

        vm.startPrank(user);
        IERC20(_weth()).approve(address(router), amountIn);
        vm.expectRevert(abi.encodeWithSelector(AgentOSRouter.InsufficientOutput.selector, 0, 1));
        router.swap(_params(_weth(), _stable(), amountIn, 1), hostile);
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(sink)), 0, "reverted: the sink keeps nothing");
        assertEq(IERC20(_weth()).balanceOf(user), amountIn, "the caller keeps their input");
        assertEq(IERC20(_weth()).balanceOf(bystander), 1 ether, "a standing approval is out of reach");
    }

    /// WETH is sitting on the Executor, and someone swaps one wei while
    /// writing a route that pulls the lot. OKX pulls through TokenApprove with
    /// `transferFrom`, and the Executor approved it for that swap's input and
    /// no more.
    function test_strayBalanceOnTheExecutorIsOutOfReach() public onFork {
        _strandOnExecutor(1 ether);
        SinkAdapter sink = new SinkAdapter();

        address mallory = makeAddr("mallory");
        vm.deal(mallory, 1 ether);
        vm.startPrank(mallory);
        IWETH(_weth()).deposit{value: 1 ether}();
        IERC20(_weth()).approve(address(router), type(uint256).max);

        // Selling WETH: the allowance is one wei's worth, the pull is the lot.
        AgentOSRouter.SwapParams memory p = _params(_weth(), _stable(), 1, 1);
        p.recipient = mallory;
        vm.expectRevert();
        router.swap(p, _sinkRoute(sink, _weth(), _stable(), 1 ether, mallory));

        // Selling something else: there is no allowance on WETH at all.
        deal(_stable(), mallory, 1e6);
        IERC20(_stable()).approve(address(router), type(uint256).max);
        p = _params(_stable(), _weth(), 1e6, 1);
        p.recipient = mallory;
        vm.expectRevert();
        router.swap(p, _sinkRoute(sink, _weth(), _stable(), 1 ether, mallory));
        vm.stopPrank();

        assertEq(IERC20(_weth()).balanceOf(address(executor)), 1 ether, "the WETH stays for the owner to rescue");
        assertEq(IERC20(_weth()).balanceOf(address(sink)), 0);
    }
}

contract BaseOkxForkTest is OkxForkTest {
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

    function _okxRouter() internal pure override returns (address) {
        return 0x67d03631FE51B741C0C00c4E16eb662AC84381df;
    }

    function _okxApprove() internal pure override returns (address) {
        return 0x57df6092665eb6058DE53939612413ff4B09114E;
    }
}

contract RobinhoodOkxForkTest is OkxForkTest {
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

    function _okxRouter() internal pure override returns (address) {
        return 0x6e2A35A7AD683cF634D91492d73bb7FF774c6919;
    }

    function _okxApprove() internal pure override returns (address) {
        return 0x42170295F1173c9e5874ea9d00c6d137E1a4f53d;
    }
}

contract ArbitrumOkxForkTest is OkxForkTest {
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

    function _okxRouter() internal pure override returns (address) {
        return 0x09f94b5Fc68e227C323A6FbaE3Bd98C97fD8c849;
    }

    function _okxApprove() internal pure override returns (address) {
        return 0x70cBb871E8f30Fc8Ce23609E9E0Ea87B6b222F58;
    }
}
