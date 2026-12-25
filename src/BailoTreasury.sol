// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Guard} from "./lib/Guard.sol";

interface IBondOf {
    function bondOf(address coin) external view returns (address);
}

interface IFeed {
    function feed() external payable;
}

/// @title  BailoTreasury
/// @notice Receives Bailo's 10% of the fees a kept hearing releases. Half can only go into the burn queue of $BAIL's own
///         bond, where all it can do is buy $BAIL and burn it. The other half can only go to the operations address.
///         Anyone can press either button. Nothing here can be redirected.
contract BailoTreasury is Guard {
    address public immutable factory;
    address public immutable operations;
    address public immutable deployer;

    /// $BAIL. Named once, by the deployer, after its launch through the factory. Then this right is gone.
    address public bail;

    /// The two halves, not paid out yet.
    uint256 public forBurn;
    uint256 public forOperations;
    /// Everything ever received.
    uint256 public received;

    event BailNamed(address coin);
    event SentToBurn(uint256 amount);
    event SentToOperations(uint256 amount);

    error OnlyDeployer();
    error AlreadyNamed();
    error NotOnBail();
    error NothingHere();
    error TransferFailed();

    constructor(address operations_, address deployer_) {
        factory = msg.sender;
        operations = operations_;
        deployer = deployer_;
    }

    /// Takes the money and does nothing else, so that paying the cut can never stop a hearing.
    receive() external payable {}

    /// @notice Names $BAIL, once. Only a coin with a bond of this factory can be named, so the burn half can end up nowhere
    ///         but in a queue that buys and burns.
    function nameBail(address coin) external {
        if (msg.sender != deployer) revert OnlyDeployer();
        if (bail != address(0)) revert AlreadyNamed();
        if (IBondOf(factory).bondOf(coin) == address(0)) revert NotOnBail();
        bail = coin;
        emit BailNamed(coin);
    }

    /// Splits what arrived since the last look into its two halves.
    function _split() internal {
        uint256 fresh = address(this).balance - forBurn - forOperations;
        received += fresh;
        forBurn += fresh / 2;
        forOperations += fresh - fresh / 2;
    }

    /// @notice Sends the burn half into $BAIL's burn queue.
    function burnShare() external lock {
        if (bail == address(0)) revert NotOnBail();
        _split();
        uint256 value = forBurn;
        if (value == 0) revert NothingHere();
        forBurn = 0;
        emit SentToBurn(value);
        IFeed(IBondOf(factory).bondOf(bail)).feed{value: value}();
    }

    /// @notice Sends the operations half to the operations address.
    function payOperations() external lock {
        _split();
        uint256 value = forOperations;
        if (value == 0) revert NothingHere();
        forOperations = 0;
        emit SentToOperations(value);
        (bool ok,) = operations.call{value: value}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Both halves as they stand, money that has just arrived included.
    function shares() external view returns (uint256 burn, uint256 ops, uint256 total) {
        uint256 fresh = address(this).balance - forBurn - forOperations;
        return (forBurn + fresh / 2, forOperations + fresh - fresh / 2, received + fresh);
    }
}
