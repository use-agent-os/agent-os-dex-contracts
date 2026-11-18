// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// The two roles the Executor recognises both live on the Router, so there is
/// one ownership to transfer and one guardian to rotate.
interface IAgentOSRouterRoles {
    function owner() external view returns (address);
    function guardian() external view returns (address);
}

/// @title AgentOSExecutor
/// @notice Runs aggregator calldata on behalf of the Router.
///
/// This is the only contract in the system that makes a call whose target and
/// payload were not written by us, and it is built so that such a call has
/// nothing to steal:
///
///   - nobody ever approves the Executor, so a hostile payload has no standing
///     allowance to spend;
///   - it holds a swap's input only for the duration of that swap, and every
///     allowance it grants is back to zero before `execute` returns;
///   - only the Router can call `execute`, and the Router has already taken the
///     fee and is going to check the outcome itself.
///
/// All accounting is by balance difference on the two tokens of the swap. A
/// balance of either that was sitting here before the swap began (a mistaken
/// transfer, a donation) is not paid out by it; the owner can `rescue` it.
///
/// That protection covers what a source can reach through an allowance, which
/// is bounded by `amountIn`. It cannot cover a source that spends its caller's
/// balance with NO allowance — WETH9's `withdraw`, an ERC-4626 `redeem`, a
/// token's own `transfer` or `burn`. Such a function must never be registered
/// as a selector; wrap it in an adapter that pulls with `transferFrom` instead
/// (see `AgentOSWrapAdapter`).
contract AgentOSExecutor is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    enum SourceStatus {
        None,
        Active,
        Removed,
        Disabled
    }

    /// One aggregator entry point. `approveTo` is the address that pulls the
    /// input token, which is not always `callTo` (OKX keeps a separate
    /// approval contract); zero means the source needs no allowance at all.
    struct Source {
        address callTo;
        address approveTo;
        SourceStatus status;
    }

    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// The only caller of `execute`, and the holder of the owner and guardian.
    address public immutable router;

    mapping(bytes32 id => Source) private _sources;
    mapping(bytes32 id => mapping(bytes4 selector => bool)) private _selectorAllowed;

    event SourceAdded(bytes32 indexed id, address callTo, address approveTo, bytes4[] selectors);
    event SourceRemoved(bytes32 indexed id);
    event SourceDisabled(bytes32 indexed id);
    event SourceEnabled(bytes32 indexed id);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error NotRouter();
    error NotOwner();
    error NotGuardianOrOwner();
    error SourceExists();
    error SourceNotActive();
    error SourceNotDisabled();
    error InvalidSource();
    error SelectorNotAllowed(bytes4 selector);
    error InsufficientInput();
    error InvalidValue();
    error NativeTransferFailed();
    error InputOverspent();
    error InvalidRecipient();

    modifier onlyOwner() {
        if (msg.sender != IAgentOSRouterRoles(router).owner()) revert NotOwner();
        _;
    }

    constructor(address router_) {
        router = router_;
    }

    /// Native output from a source, and native a source hands back, arrive here.
    receive() external payable {}

    // ---------------------------------------------------------------------
    // Sources
    // ---------------------------------------------------------------------

    /// @notice Registers an aggregator. An id is written once: it can be
    /// switched off and on again, or removed, but never edited or reused, so
    /// the meaning of an id the gateway already trusts cannot change underneath
    /// it.
    function addSource(bytes32 id, address callTo, address approveTo, bytes4[] calldata selectors) external onlyOwner {
        if (_sources[id].status != SourceStatus.None) revert SourceExists();
        if (id == bytes32(0) || selectors.length == 0 || !_isUsableTarget(callTo)) revert InvalidSource();
        // A wrong allowance target makes a source that can never work, on an id
        // that can never be given to the right one.
        if (approveTo != address(0) && !_isUsableTarget(approveTo)) revert InvalidSource();

        _sources[id] = Source({callTo: callTo, approveTo: approveTo, status: SourceStatus.Active});
        for (uint256 i = 0; i < selectors.length; i++) {
            _selectorAllowed[id][selectors[i]] = true;
        }

        emit SourceAdded(id, callTo, approveTo, selectors);
    }

    /// @notice Turns a source off until the owner turns it back on. Open to
    /// the guardian: it is the fast response to a compromised aggregator, and
    /// because it can be undone, a guardian key that is itself compromised
    /// cannot cost an id for good.
    function disableSource(bytes32 id) external {
        IAgentOSRouterRoles roles = IAgentOSRouterRoles(router);
        if (msg.sender != roles.owner() && msg.sender != roles.guardian()) revert NotGuardianOrOwner();
        if (_sources[id].status != SourceStatus.Active) revert SourceNotActive();

        _sources[id].status = SourceStatus.Disabled;

        emit SourceDisabled(id);
    }

    /// @notice Turns a disabled source back on, exactly as it was registered.
    function enableSource(bytes32 id) external onlyOwner {
        if (_sources[id].status != SourceStatus.Disabled) revert SourceNotDisabled();

        _sources[id].status = SourceStatus.Active;

        emit SourceEnabled(id);
    }

    /// @notice Turns a source off for good, whether it is active or disabled.
    function removeSource(bytes32 id) external onlyOwner {
        SourceStatus status = _sources[id].status;
        if (status != SourceStatus.Active && status != SourceStatus.Disabled) revert SourceNotActive();

        _sources[id].status = SourceStatus.Removed;

        emit SourceRemoved(id);
    }

    function getSource(bytes32 id) external view returns (address callTo, address approveTo, SourceStatus status) {
        Source storage source = _sources[id];
        return (source.callTo, source.approveTo, source.status);
    }

    function isSelectorAllowed(bytes32 id, bytes4 selector) external view returns (bool) {
        return _sources[id].status == SourceStatus.Active && _selectorAllowed[id][selector];
    }

    // ---------------------------------------------------------------------
    // Execution
    // ---------------------------------------------------------------------

    /// @notice Spends `amountIn` of `tokenIn` through a registered source and
    /// forwards whatever `tokenOut` arrives to `recipient`.
    /// @dev The Router has already delivered `amountIn` (as `msg.value` for
    /// native, by transfer otherwise) and compares the recipient's balance
    /// against the caller's minimum afterwards, so this function reports only
    /// what it gave back.
    /// @return refunded Input the source did not consume, returned to `refundTo`.
    function execute(
        bytes32 sourceId,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        address recipient,
        address refundTo,
        bytes calldata callData
    ) external payable nonReentrant returns (uint256 refunded) {
        if (msg.sender != router) revert NotRouter();

        Source memory source = _activeSource(sourceId, callData);

        uint256 inFloor = _acceptInput(tokenIn, amountIn, source.approveTo);
        uint256 outBefore = _balanceOf(tokenOut);

        (bool ok, bytes memory returndata) = source.callTo.call{value: msg.value}(callData);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }

        if (tokenIn != NATIVE && source.approveTo != address(0)) {
            IERC20(tokenIn).forceApprove(source.approveTo, 0);
        }

        uint256 amountOut = _balanceOf(tokenOut) - outBefore;
        if (amountOut != 0) _send(tokenOut, recipient, amountOut);

        // A source may use up to `amountIn` of the sell token and not a wei of
        // what was here before. Nothing reachable through the allowance can
        // break this; it is here for a source that should never have been
        // registered.
        uint256 inAfter = _balanceOf(tokenIn);
        if (inAfter < inFloor) revert InputOverspent();
        if (inAfter > inFloor) {
            refunded = inAfter - inFloor;
            _send(tokenIn, refundTo, refunded);
        }
    }

    /// @notice Moves a stray balance out. A swap's input and output never rest
    /// here between transactions, so what remains is by definition stray:
    /// mistaken transfers, donations, and anything a source paid out in a token
    /// that was neither side of the swap. `nonReentrant` keeps this from
    /// running in the middle of a swap.
    function rescue(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert InvalidRecipient();
        _send(token, to, amount);
        emit Rescued(token, to, amount);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /// A contract, and neither of the two that make up this system.
    function _isUsableTarget(address target) private view returns (bool) {
        return target.code.length != 0 && target != router && target != address(this);
    }

    function _activeSource(bytes32 sourceId, bytes calldata callData) private view returns (Source memory source) {
        source = _sources[sourceId];
        if (source.status != SourceStatus.Active) revert SourceNotActive();

        bytes4 selector = callData.length < 4 ? bytes4(0) : bytes4(callData[:4]);
        if (callData.length < 4 || !_selectorAllowed[sourceId][selector]) revert SelectorNotAllowed(selector);
    }

    /// Lets the source pull this swap's input. That the input really arrived is
    /// the Router's check — it measures the transfer — so `held - amountIn` is
    /// exactly what was here beforehand; the comparison below is a backstop.
    /// @return inFloor What was already here before the input arrived. Anything
    /// above it once the source has run is this swap's leftover and goes back.
    function _acceptInput(address tokenIn, uint256 amountIn, address approveTo) private returns (uint256 inFloor) {
        if (tokenIn == NATIVE) {
            if (msg.value != amountIn) revert InvalidValue();
            return address(this).balance - amountIn;
        }

        if (msg.value != 0) revert InvalidValue();
        uint256 held = IERC20(tokenIn).balanceOf(address(this));
        if (held < amountIn) revert InsufficientInput();
        if (approveTo != address(0)) IERC20(tokenIn).forceApprove(approveTo, amountIn);
        return held - amountIn;
    }

    function _balanceOf(address token) private view returns (uint256) {
        return token == NATIVE ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    function _send(address token, address to, uint256 amount) private {
        if (token == NATIVE) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }
}
