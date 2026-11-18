// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IMintable {
    function mint(address to, uint256 amount) external;
}

/// Holds the allowance on behalf of a MockSource, the way OKX's
/// DexTokenApprove sits apart from its router.
contract MockSpender {
    using SafeERC20 for IERC20;

    address public source;

    function setSource(address source_) external {
        source = source_;
    }

    function pull(address token, address from, address to, uint256 amount) external {
        require(msg.sender == source, "MockSpender: not source");
        IERC20(token).safeTransferFrom(from, to, amount);
    }
}

/// Stands in for an aggregator router. The caller says exactly how much input
/// is pulled and how much output is paid, so a test controls both sides.
contract MockSource {
    using SafeERC20 for IERC20;

    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    error Boom(uint256 code);

    MockSpender public immutable spender;

    constructor(MockSpender spender_) {
        spender = spender_;
    }

    receive() external payable {}

    function swap(address tokenIn, uint256 pullAmount, address tokenOut, uint256 outAmount, address payTo)
        external
        payable
    {
        if (tokenIn == NATIVE) {
            require(msg.value >= pullAmount, "MockSource: value");
            if (msg.value > pullAmount) {
                (bool refunded,) = msg.sender.call{value: msg.value - pullAmount}("");
                require(refunded, "MockSource: refund");
            }
        } else if (address(spender) == address(0)) {
            IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), pullAmount);
        } else {
            spender.pull(tokenIn, msg.sender, address(this), pullAmount);
        }

        if (tokenOut == NATIVE) {
            (bool paid,) = payTo.call{value: outAmount}("");
            require(paid, "MockSource: pay");
        } else {
            IMintable(tokenOut).mint(payTo, outAmount);
        }
    }

    function fail() external pure {
        revert Boom(42);
    }

    /// Calls back into `target` mid-swap and surfaces whatever it reverts with.
    function reenter(address target, bytes calldata data) external payable {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function notWhitelisted() external pure {}
}
