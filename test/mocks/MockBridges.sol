// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AgentOSBridge} from "../../src/AgentOSBridge.sol";

/// Relay's Depository, as far as AgentOSBridge can tell: pulls an ERC-20 from
/// its caller, takes the coin as value, and says who the deposit is for.
contract MockRelayDepository {
    using SafeERC20 for IERC20;

    event RelayNativeDeposit(address from, uint256 amount, bytes32 id);
    event RelayErc20Deposit(address from, address token, uint256 amount, bytes32 id);

    function depositNative(address depositor, bytes32 id) external payable {
        emit RelayNativeDeposit(depositor, msg.value, id);
    }

    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external {
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit RelayErc20Deposit(depositor, token, amount, id);
    }
}

/// Across's escrow: `store` pulls an ERC-20 from its caller, or takes the coin
/// as value with `token` and `amount` zero.
contract MockAcrossStore {
    using SafeERC20 for IERC20;

    event Stored(bytes32 indexed orderId, address token, uint256 amount);

    error BadNativeArgs();

    function store(bytes32 orderId, address token, uint256 amount) external payable {
        if (msg.value != 0) {
            if (token != address(0) || amount != 0) revert BadNativeArgs();
            emit Stored(orderId, address(0), msg.value);
            return;
        }
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        emit Stored(orderId, token, amount);
    }
}

/// A source that should never have been registered. Each mode breaks one
/// thing AgentOSBridge has to notice.
contract RogueBridge {
    enum Mode {
        TakeHalf,
        TakeNothing,
        Fail,
        Reenter,
        SendCoinBack
    }

    Mode public mode;
    AgentOSBridge public bridge;

    error RogueFailure();

    function set(Mode mode_, AgentOSBridge bridge_) external {
        mode = mode_;
        bridge = bridge_;
    }

    function depositNative(address, bytes32) external payable {
        _act(address(0), 0);
    }

    function depositErc20(address, address token, uint256 amount, bytes32) external {
        _act(token, amount);
    }

    function store(bytes32, address token, uint256 amount) external payable {
        _act(token, amount);
    }

    function _act(address token, uint256 amount) private {
        if (mode == Mode.Fail) revert RogueFailure();
        if (mode == Mode.Reenter) {
            AgentOSBridge.BridgeParams memory p;
            bridge.bridge(p);
            return;
        }
        if (mode == Mode.SendCoinBack) {
            (bool ok,) = msg.sender.call{value: msg.value}("");
            require(ok, "bridge accepted the coin back");
            return;
        }
        if (mode == Mode.TakeHalf && token != address(0)) {
            IERC20(token).transferFrom(msg.sender, address(this), amount / 2);
        }
    }
}

/// A fee recipient that refuses the native coin.
contract RejectingRecipient {
    receive() external payable {
        revert("no coin, thanks");
    }
}

/// A token that calls back into the Bridge from inside `transferFrom`.
contract ReentrantToken {
    AgentOSBridge public bridge;

    function set(AgentOSBridge bridge_) external {
        bridge = bridge_;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }

    function transferFrom(address, address, uint256) external returns (bool) {
        AgentOSBridge.BridgeParams memory p;
        bridge.bridge(p);
        return true;
    }
}

/// A fee recipient that calls back into the Bridge when it is paid the coin.
contract ReentrantRecipient {
    AgentOSBridge public bridge;

    function set(AgentOSBridge bridge_) external {
        bridge = bridge_;
    }

    receive() external payable {
        AgentOSBridge.BridgeParams memory p;
        bridge.bridge(p);
    }
}

/// A token whose allowance never runs down: `transferFrom` checks it and does
/// not spend it, so an approval outlives the transfer it was given for.
contract StickyAllowanceToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    /// Checks the allowance and never spends it.
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allowance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}
