// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";

/// @dev Needs more than the transfer/send stipend; records what actually arrived.
contract RecordingSweepReceiver {
    uint256 public received;
    uint256 public calls;
    bool public rejecting;

    event PaymentReceived(address indexed sender, uint256 amount);

    function setRejecting(bool value) external {
        rejecting = value;
    }

    receive() external payable {
        require(!rejecting, "recipient rejected ETH");
        received += msg.value;
        ++calls;
        emit PaymentReceived(msg.sender, msg.value);
    }
}

/// @dev The callback is the actual owner, so onlyOwner cannot mask a missing reentrancy guard.
///      Returning a wei also prevents NothingToSweep from masking a missing guard.
contract RefundingSweepOwner {
    TimeLockMerkleDropH20 public immutable drop;
    address payable public immutable innerRecipient;
    bool public bubble;
    bool public innerSucceeded;
    bytes public innerError;
    uint256 public callbacks;
    uint256 public balanceSeen;

    event CallbackCompleted(uint256 amount, bool innerSucceeded);

    constructor(TimeLockMerkleDropH20 drop_, address payable innerRecipient_) {
        drop = drop_;
        innerRecipient = innerRecipient_;
    }

    function acceptOwnership() external {
        drop.acceptOwnership();
    }

    function setBubble(bool value) external {
        bubble = value;
    }

    function sweep(address payable to) external {
        drop.sweepAfterExpiry(to);
    }

    receive() external payable {
        require(msg.sender == address(drop), "only test vault");
        ++callbacks;
        balanceSeen = address(drop).balance;
        (bool refunded,) = address(drop).call{value: 1}("");
        require(refunded, "refund failed");
        (innerSucceeded, innerError) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (innerRecipient)));
        if (bubble && !innerSucceeded) {
            bytes memory err = innerError;
            assembly ("memory-safe") {
                revert(add(err, 32), mload(err))
            }
        }
        emit CallbackCompleted(msg.value, innerSucceeded);
    }
}

/// @dev Test-only ETH injection through the EVM, without calling the vault's receive function.
contract ForcedEther {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}
