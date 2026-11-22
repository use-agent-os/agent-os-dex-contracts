// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// Relay's Depository: where a cross-chain order is funded. The depositor is an
/// argument, not `msg.sender`, and the order is identified by `id` alone.
interface IRelayDepository {
    function depositNative(address depositor, bytes32 id) external payable;
    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external;
}

/// Across's escrow for an order quoted by its v1 API. An ERC-20 is pulled from
/// the caller; the native coin travels as value, with `token` and `amount` zero.
interface IAcrossStore {
    function store(bytes32 orderId, address token, uint256 amount) external payable;
}

/// @title AgentOSBridge
/// @notice The contract users approve and call to bridge. It takes the AgentOS
/// fee out of the token first and deposits the rest into a registered bridge on
/// the caller's behalf.
///
/// Unlike the Router, it runs no calldata it did not write. A source is a bridge
/// contract plus the one call shape this contract knows how to make to it, so
/// the caller chooses only the token, the amount and the order id: the
/// depositor is always `msg.sender` and the amount deposited is always what is
/// left after the fee. On the tokens the caller names it calls `balanceOf`,
/// `transferFrom(msg.sender, ...)` and an approval of exactly the deposit to
/// the bridge, so an approval given to it can be spent by its owner only.
///
/// What it cannot do is see the other chain. Who receives what, and where, is
/// fixed by the order the bridge quoted off-chain under `orderId`; this
/// contract funds that order and has no way to check its terms. There is no
/// `minAmountOut` here, and a wrong `orderId` is a deposit the bridge has to
/// refund under its own rules. `destinationChainId` and `recipient` are
/// recorded for whoever reads the event and are never acted on.
///
/// For the same reason `Bridged` proves only that this contract took a fee and
/// made a deposit. Every field in it is the caller's choice, the token
/// included: anyone can emit one for a token they deployed, under any order id.
/// An indexer counts it only for tokens it knows and only against the bridge's
/// own record of that order.
contract AgentOSBridge is Ownable2Step, Pausable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// The call shape of a source. A bridge with any other entry point needs a
    /// new version of this contract; that is the price of forwarding nothing.
    enum SourceKind {
        None,
        RelayDepository,
        AcrossStore
    }

    enum SourceStatus {
        None,
        Active,
        Removed,
        Disabled
    }

    struct Source {
        address target;
        SourceKind kind;
        SourceStatus status;
    }

    struct BridgeParams {
        /// Which registered bridge takes the deposit. Also the analytics tag.
        bytes32 sourceId;
        /// `NATIVE` for the chain's coin.
        address token;
        /// Gross amount taken from the caller, fee included.
        uint256 amountIn;
        /// What the bridge was quoted for. Must equal `amountIn` less the fee:
        /// an order funded with any other amount is not the order quoted.
        uint256 netAmount;
        /// The bridge's own id for the order being funded.
        bytes32 orderId;
        /// Emitted, never read.
        uint256 destinationChainId;
        /// Who the order pays on the destination chain. Emitted, never read.
        address recipient;
        uint256 deadline;
    }

    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// 1%. A constant, so no key can raise the fee past it.
    uint16 public constant MAX_FEE_BPS = 100;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    address public feeRecipient;
    uint16 public feeBps;
    /// May pause bridging and disable a source, and nothing else.
    address public guardian;

    mapping(bytes32 id => Source) private _sources;
    /// Orders this contract has already funded, per caller and source.
    mapping(address sender => mapping(bytes32 sourceId => mapping(bytes32 orderId => bool))) private _funded;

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
    event SourceAdded(bytes32 indexed id, address target, SourceKind kind);
    event SourceRemoved(bytes32 indexed id);
    event SourceDisabled(bytes32 indexed id);
    event SourceEnabled(bytes32 indexed id);
    event FeeUpdated(uint16 previousBps, uint16 newBps);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event GuardianUpdated(address indexed previousGuardian, address indexed newGuardian);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error Expired();
    error ZeroAmount();
    error ZeroOrderId();
    error InvalidRecipient();
    error InvalidDestination();
    error InvalidValue();
    error NetAmountMismatch(uint256 netAmount, uint256 expected);
    error OrderAlreadyFunded();
    error InsufficientInput();
    error DepositIncomplete();
    error SourceExists();
    error SourceNotActive();
    error SourceNotDisabled();
    error InvalidSource();
    error FeeTooHigh();
    error InvalidFeeRecipient();
    error NotGuardianOrOwner();
    error RenounceDisabled();
    error NativeTransferFailed();

    /// @dev `initialOwner` is passed in rather than taken from `msg.sender`
    /// because deployment goes through a CREATE2 factory.
    constructor(address initialOwner, address initialFeeRecipient, uint16 initialFeeBps) Ownable(initialOwner) {
        _setFee(initialFeeBps);
        _setFeeRecipient(initialFeeRecipient);
    }

    // ---------------------------------------------------------------------
    // Bridge
    // ---------------------------------------------------------------------

    /// @notice Takes `p.amountIn` of `p.token` from the caller, sends the fee
    /// to the fee recipient and deposits the rest into `p.sourceId` for order
    /// `p.orderId`, with the caller as depositor.
    /// @return netAmount What the bridge received.
    function bridge(BridgeParams calldata p) external payable nonReentrant whenNotPaused returns (uint256 netAmount) {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amountIn == 0) revert ZeroAmount();
        if (p.orderId == bytes32(0)) revert ZeroOrderId();
        if (p.recipient == address(0)) revert InvalidRecipient();
        // A deposit for this same chain is not a bridge, and an order for it
        // is not one this contract's sources would have quoted.
        if (p.destinationChainId == 0 || p.destinationChainId == block.chainid) revert InvalidDestination();

        Source memory source = _sources[p.sourceId];
        if (source.status != SourceStatus.Active) revert SourceNotActive();

        uint256 feeAmount = (p.amountIn * feeBps) / BPS_DENOMINATOR;
        netAmount = p.amountIn - feeAmount;
        // The order was quoted for one amount. If the fee moved between the
        // quote and this call, funding it with what is left now would be
        // funding a different order.
        if (netAmount != p.netAmount) revert NetAmountMismatch(netAmount, p.netAmount);

        // An order is filled once. A second deposit under the same id — a
        // caller retrying a transaction it thought was lost — would sit in the
        // bridge with nothing on-chain saying whose it is. Keyed by caller, so
        // nobody can use up an id that is somebody else's to fund.
        if (_funded[msg.sender][p.sourceId][p.orderId]) revert OrderAlreadyFunded();
        _funded[msg.sender][p.sourceId][p.orderId] = true;

        if (p.token == NATIVE) {
            _bridgeNative(source, p, feeAmount, netAmount);
        } else {
            _bridgeErc20(source, p, feeAmount, netAmount);
        }

        emit Bridged(
            msg.sender,
            p.sourceId,
            p.orderId,
            p.token,
            p.amountIn,
            feeAmount,
            netAmount,
            p.destinationChainId,
            p.recipient
        );
    }

    function _bridgeNative(Source memory source, BridgeParams calldata p, uint256 feeAmount, uint256 netAmount)
        private
    {
        if (msg.value != p.amountIn) revert InvalidValue();
        if (feeAmount != 0) {
            (bool ok,) = feeRecipient.call{value: feeAmount}("");
            if (!ok) revert NativeTransferFailed();
        }

        if (source.kind == SourceKind.RelayDepository) {
            IRelayDepository(source.target).depositNative{value: netAmount}(msg.sender, p.orderId);
        } else {
            IAcrossStore(source.target).store{value: netAmount}(p.orderId, address(0), 0);
        }
    }

    function _bridgeErc20(Source memory source, BridgeParams calldata p, uint256 feeAmount, uint256 netAmount) private {
        if (msg.value != 0) revert InvalidValue();
        IERC20 token = IERC20(p.token);

        // Straight from the caller to the fee recipient: the fee never sits here.
        if (feeAmount != 0) token.safeTransferFrom(msg.sender, feeRecipient, feeAmount);

        // Measured, not assumed: a token that keeps a cut of its own transfers
        // would leave this contract short of what the order was quoted for,
        // and a balance that happened to be lying here must not make it up.
        uint256 held = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), netAmount);
        if (token.balanceOf(address(this)) - held < netAmount) revert InsufficientInput();

        token.forceApprove(source.target, netAmount);
        if (source.kind == SourceKind.RelayDepository) {
            IRelayDepository(source.target).depositErc20(msg.sender, p.token, netAmount, p.orderId);
        } else {
            IAcrossStore(source.target).store(p.orderId, p.token, netAmount);
        }

        // The bridge must have taken exactly the deposit: less, and an order
        // was recorded that was not funded; more is not reachable through an
        // allowance of `netAmount`, and is here for a source that should never
        // have been registered.
        if (token.balanceOf(address(this)) != held) revert DepositIncomplete();
        if (token.allowance(address(this), source.target) != 0) token.forceApprove(source.target, 0);
    }

    // ---------------------------------------------------------------------
    // Sources
    // ---------------------------------------------------------------------

    /// @notice Registers a bridge. An id is written once: it can be disabled
    /// and re-enabled, or removed for good, but never edited or reused, so
    /// what `Bridged.sourceId` means never changes.
    function addSource(bytes32 id, address target, SourceKind kind) external onlyOwner {
        if (_sources[id].status != SourceStatus.None) revert SourceExists();
        if (id == bytes32(0) || kind == SourceKind.None) revert InvalidSource();
        // A wrong address makes a source that can never work, on an id that
        // can never be given to the right one.
        if (target.code.length == 0 || target == address(this)) revert InvalidSource();

        _sources[id] = Source({target: target, kind: kind, status: SourceStatus.Active});

        emit SourceAdded(id, target, kind);
    }

    /// @notice Stops a source. Open to the guardian so that stopping is fast.
    function disableSource(bytes32 id) external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardianOrOwner();
        if (_sources[id].status != SourceStatus.Active) revert SourceNotActive();

        _sources[id].status = SourceStatus.Disabled;

        emit SourceDisabled(id);
    }

    function enableSource(bytes32 id) external onlyOwner {
        if (_sources[id].status != SourceStatus.Disabled) revert SourceNotDisabled();

        _sources[id].status = SourceStatus.Active;

        emit SourceEnabled(id);
    }

    function removeSource(bytes32 id) external onlyOwner {
        SourceStatus status = _sources[id].status;
        if (status != SourceStatus.Active && status != SourceStatus.Disabled) revert SourceNotActive();

        _sources[id].status = SourceStatus.Removed;

        emit SourceRemoved(id);
    }

    /// @notice Whether `sender` has already funded `orderId` on `sourceId`
    /// through this contract.
    function isFunded(address sender, bytes32 sourceId, bytes32 orderId) external view returns (bool) {
        return _funded[sender][sourceId][orderId];
    }

    function getSource(bytes32 id) external view returns (address target, SourceKind kind, SourceStatus status) {
        Source storage source = _sources[id];
        return (source.target, source.kind, source.status);
    }

    // ---------------------------------------------------------------------
    // Administration
    // ---------------------------------------------------------------------

    function setFee(uint16 newFeeBps) external onlyOwner {
        _setFee(newFeeBps);
    }

    function setFeeRecipient(address newFeeRecipient) external onlyOwner {
        _setFeeRecipient(newFeeRecipient);
    }

    function setGuardian(address newGuardian) external onlyOwner {
        emit GuardianUpdated(guardian, newGuardian);
        guardian = newGuardian;
    }

    /// @notice Stops `bridge`. Open to the guardian so that stopping is fast;
    /// starting again is the owner's call alone.
    function pause() external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardianOrOwner();
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Sends out a balance that should not be here. Nothing is meant to
    /// stay in this contract between calls: a bridge call ends with the token
    /// balance it started with, and there is no way to receive the native coin
    /// other than a forced send.
    function rescue(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert InvalidRecipient();
        if (token == NATIVE) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
        emit Rescued(token, to, amount);
    }

    /// @dev An ownerless Bridge could never change its fee, add a source, or be
    /// unpaused. Hand ownership to another address instead.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _setFee(uint16 newFeeBps) private {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        emit FeeUpdated(feeBps, newFeeBps);
        feeBps = newFeeBps;
    }

    function _setFeeRecipient(address newFeeRecipient) private {
        if (newFeeRecipient == address(0) || newFeeRecipient == address(this)) revert InvalidFeeRecipient();
        emit FeeRecipientUpdated(feeRecipient, newFeeRecipient);
        feeRecipient = newFeeRecipient;
    }
}
