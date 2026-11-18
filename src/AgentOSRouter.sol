// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {AgentOSExecutor} from "./AgentOSExecutor.sol";

/// @title AgentOSRouter
/// @notice The contract users approve and call. It takes the AgentOS fee out of
/// the sell token first, hands the rest to the Executor to swap through a
/// registered aggregator, and refuses to finish unless the recipient ended up
/// with at least the minimum the caller asked for.
///
/// The Router never forwards a caller's calldata anywhere but to its own
/// Executor. On the tokens the caller names it calls exactly two functions,
/// `balanceOf` and `transferFrom(msg.sender, ...)`, so an approval given to it
/// can be spent by its owner and by nobody else. Running the aggregator's
/// calldata is the Executor's job, and the Executor holds no approvals.
contract AgentOSRouter is Ownable2Step, Pausable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct SwapParams {
        /// Which registered aggregator runs the swap. Also the analytics tag.
        bytes32 sourceId;
        /// `NATIVE` for the chain's coin.
        address tokenIn;
        address tokenOut;
        /// Gross amount taken from the caller, fee included.
        uint256 amountIn;
        /// Checked against what the recipient actually received.
        uint256 minAmountOut;
        address recipient;
        uint256 deadline;
        /// Opaque reference to the off-chain quote. Emitted, never read.
        bytes32 quoteId;
    }

    address public constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// 1%. A constant, so no key can raise the fee past it.
    uint16 public constant MAX_FEE_BPS = 100;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    /// Deployed by this contract's constructor and bound to it for good.
    AgentOSExecutor public immutable executor;

    address public feeRecipient;
    uint16 public feeBps;
    /// May pause swaps and disable a source, and nothing else.
    address public guardian;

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
    event FeeUpdated(uint16 previousBps, uint16 newBps);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event GuardianUpdated(address indexed previousGuardian, address indexed newGuardian);

    error Expired();
    error ZeroAmount();
    error ZeroMinAmountOut();
    error SameToken();
    error InvalidRecipient();
    error InvalidValue();
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error FeeTooHigh();
    error InvalidFeeRecipient();
    error NotGuardianOrOwner();
    error RenounceDisabled();
    error NativeTransferFailed();
    error InsufficientInput();

    /// @dev `initialOwner` is passed in rather than taken from `msg.sender`
    /// because deployment goes through a CREATE2 factory.
    constructor(address initialOwner, address initialFeeRecipient, uint16 initialFeeBps) Ownable(initialOwner) {
        executor = new AgentOSExecutor(address(this));
        _setFee(initialFeeBps);
        _setFeeRecipient(initialFeeRecipient);
    }

    // ---------------------------------------------------------------------
    // Swap
    // ---------------------------------------------------------------------

    /// @notice Sells `p.amountIn` of `p.tokenIn` for `p.tokenOut`.
    /// @param callData The aggregator's calldata, quoted for the net amount
    /// (`amountIn` less the fee) with the Executor as taker and recipient.
    /// @return amountOut What `p.recipient` received, measured on its balance.
    function swap(SwapParams calldata p, bytes calldata callData)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256 amountOut)
    {
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amountIn == 0) revert ZeroAmount();
        // A zero minimum would let a swap "succeed" having delivered nothing.
        if (p.minAmountOut == 0) revert ZeroMinAmountOut();
        if (p.tokenIn == p.tokenOut) revert SameToken();
        if (p.recipient == address(0) || p.recipient == address(this) || p.recipient == address(executor)) {
            revert InvalidRecipient();
        }

        uint256 feeAmount = (p.amountIn * feeBps) / BPS_DENOMINATOR;
        uint256 recipientBefore = _balanceOf(p.tokenOut, p.recipient);

        uint256 refunded = _collectAndExecute(p, feeAmount, callData);

        // Measured here, on the recipient, and not taken from the Executor's
        // word: this is the number the caller's minimum is about, and it stays
        // right for tokens that take a cut on transfer.
        amountOut = _balanceOf(p.tokenOut, p.recipient) - recipientBefore;
        if (amountOut < p.minAmountOut) revert InsufficientOutput(amountOut, p.minAmountOut);

        _emitSwapped(p, feeAmount, amountOut, refunded);
    }

    /// Its own frame only because ten values do not fit beside `swap`'s locals.
    function _emitSwapped(SwapParams calldata p, uint256 feeAmount, uint256 amountOut, uint256 refunded) private {
        emit Swapped(
            msg.sender,
            p.recipient,
            p.sourceId,
            p.tokenIn,
            p.tokenOut,
            p.amountIn,
            feeAmount,
            amountOut,
            refunded,
            p.quoteId
        );
    }

    /// Moves the fee to the fee recipient and the rest to the Executor, then
    /// has the Executor run the swap.
    function _collectAndExecute(SwapParams calldata p, uint256 feeAmount, bytes calldata callData)
        private
        returns (uint256 refunded)
    {
        uint256 netAmount = p.amountIn - feeAmount;

        if (p.tokenIn == NATIVE) {
            if (msg.value != p.amountIn) revert InvalidValue();
            if (feeAmount != 0) {
                (bool ok,) = feeRecipient.call{value: feeAmount}("");
                if (!ok) revert NativeTransferFailed();
            }
            return executor.execute{value: netAmount}(
                p.sourceId, p.tokenIn, p.tokenOut, netAmount, p.recipient, msg.sender, callData
            );
        }

        if (msg.value != 0) revert InvalidValue();
        // Straight from the caller to where it is going: the Router never
        // holds a token, so there is never a Router balance to drain.
        if (feeAmount != 0) IERC20(p.tokenIn).safeTransferFrom(msg.sender, feeRecipient, feeAmount);

        // Measured, not assumed: a token that keeps a cut of its own transfers
        // would leave the Executor short, and a balance that happened to be
        // lying there must not be what makes up the difference.
        uint256 executorBefore = IERC20(p.tokenIn).balanceOf(address(executor));
        IERC20(p.tokenIn).safeTransferFrom(msg.sender, address(executor), netAmount);
        if (IERC20(p.tokenIn).balanceOf(address(executor)) - executorBefore < netAmount) {
            revert InsufficientInput();
        }

        return executor.execute(p.sourceId, p.tokenIn, p.tokenOut, netAmount, p.recipient, msg.sender, callData);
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

    /// @notice Stops `swap`. Open to the guardian so that stopping is fast;
    /// starting again is the owner's call alone.
    function pause() external {
        if (msg.sender != owner() && msg.sender != guardian) revert NotGuardianOrOwner();
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @dev An ownerless Router could never change its fee, add a source, or be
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
        if (newFeeRecipient == address(0) || newFeeRecipient == address(this) || newFeeRecipient == address(executor)) {
            revert InvalidFeeRecipient();
        }
        emit FeeRecipientUpdated(feeRecipient, newFeeRecipient);
        feeRecipient = newFeeRecipient;
    }

    function _balanceOf(address token, address account) private view returns (uint256) {
        return token == NATIVE ? account.balance : IERC20(token).balanceOf(account);
    }
}
