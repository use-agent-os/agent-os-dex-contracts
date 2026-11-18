// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IWETH9 is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title AgentOSWrapAdapter
/// @notice The Executor's `wrap` source: WETH9's `deposit()` and
/// `withdraw(uint256)`, with one difference that is the whole reason this
/// contract exists.
///
/// WETH9's own `withdraw` burns the CALLER's balance and asks for no allowance.
/// Registered directly as a source, it would let any swapper name an amount and
/// unwrap whatever WETH the Executor happened to hold — including WETH that
/// arrived there from 0x calldata replayed outside the Router. Here `withdraw`
/// first pulls the WETH with `transferFrom`, so it can take no more than the
/// allowance the Executor granted for that one swap: `amountIn` of the sell
/// token, and nothing at all when the sell token is something else.
///
/// Stateless and open to anyone: every function moves only what its caller
/// sent or approved, and hands the result straight back.
contract AgentOSWrapAdapter {
    using SafeERC20 for IERC20;

    IWETH9 public immutable weth;

    error NativeTransferFailed();
    error OnlyWeth();

    constructor(address weth_) {
        weth = IWETH9(weth_);
    }

    /// Only WETH9 pays this contract, and only in the middle of `withdraw`.
    receive() external payable {
        if (msg.sender != address(weth)) revert OnlyWeth();
    }

    /// @notice Wraps `msg.value` and sends the WETH to the caller.
    function deposit() external payable {
        weth.deposit{value: msg.value}();
        IERC20(address(weth)).safeTransfer(msg.sender, msg.value);
    }

    /// @notice Pulls `amount` WETH from the caller — which must have approved
    /// it — and sends back the same amount of native coin.
    function withdraw(uint256 amount) external {
        IERC20(address(weth)).safeTransferFrom(msg.sender, address(this), amount);
        weth.withdraw(amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert NativeTransferFailed();
    }
}
