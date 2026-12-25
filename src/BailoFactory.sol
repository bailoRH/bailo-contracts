// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BailBond, NewCoin, Status, Terms} from "./BailBond.sol";
import {BailoTreasury} from "./BailoTreasury.sol";
import {Clones} from "./lib/Clones.sol";
import {Guard} from "./lib/Guard.sol";
import {ICoin, IPonsFactory, LaunchedToken} from "./interfaces/IPons.sol";

/// @title  BailoFactory
/// @notice Creates one bond per coin. It launches new coins on the launchpad with the bond as launcher and fee recipient,
///         and takes in coins that already trade. It has no owner, keeps no money and cannot touch a bond it made.
contract BailoFactory is Guard {
    IPonsFactory public immutable pons;
    /// The one body every bond is a copy of.
    address public immutable body;
    BailoTreasury public immutable treasury;

    /// Every bond ever made, oldest first.
    address[] public bonds;
    mapping(address bond => bool) public isBond;
    /// The bond a coin is on, or was on last.
    mapping(address coin => address) public bondOf;
    mapping(address dev => address[]) internal _bondsBy;

    event BondMade(address indexed coin, address indexed dev, address indexed bond, bool newCoin);
    event Seated(address indexed coin, address indexed bond);

    error NotABond();
    error CoinHasABond();
    error NotAPonsCoin();
    error OnlyEthPairs();
    error NotFeeRecipient();
    error TransferFailed();

    constructor(address pons_, address poolManager_, address hook_, address operations) {
        pons = IPonsFactory(pons_);
        treasury = new BailoTreasury(operations, msg.sender);
        body = address(new BailBond(pons_, poolManager_, hook_, address(treasury)));
    }

    /// @notice A new coin. One transaction: the coin launches, the bond buys the bag on the curve and the bond is on bail.
    ///         Send the launchpad's fee, the price of the bag and any cash; what is left over comes back.
    /// @param  bagBps the bag, in hundredths of a percent of supply: 300 to 1000
    function launch(NewCoin calldata c, Terms calldata terms, uint256 bagBps, uint256 cash)
        external
        payable
        lock
        returns (address coin, address bond)
    {
        bond = _make();
        coin = BailBond(payable(bond)).launch{value: msg.value}(c, terms, bagBps, cash, msg.sender);
        bondOf[coin] = bond;
        emit BondMade(coin, msg.sender, bond, true);
        emit Seated(coin, bond);
    }

    /// @notice A coin that already trades. Only its current fee recipient can bring it: approve the bag to this contract,
    ///         call this, then make the bond the coin's fee recipient on the launchpad. `BailBond.begin` starts the clock.
    ///         ETH sent along is cash bail.
    function post(address coin, Terms calldata terms, uint256 bag) external payable lock returns (address bond) {
        LaunchedToken memory t = pons.getLaunchedToken(coin);
        if (!t.exists) revert NotAPonsCoin();
        if (t.pairToken != address(0)) revert OnlyEthPairs();
        if (t.creatorFeeRecipient != msg.sender) revert NotFeeRecipient();
        bond = _make();
        BailBond(payable(bond)).post{value: msg.value}(coin, terms, bag, msg.sender);
        emit BondMade(coin, msg.sender, bond, false);
        if (!ICoin(coin).transferFrom(msg.sender, bond, bag)) revert TransferFailed();
    }

    /// @notice A bond of an existing coin takes the coin's seat when its clock starts. A coin has one bond at a time, and a
    ///         burned one keeps its seat for good.
    function seat(address coin) external {
        if (!isBond[msg.sender]) revert NotABond();
        address before = bondOf[coin];
        if (before != address(0) && BailBond(payable(before)).status() != Status.Closed) revert CoinHasABond();
        bondOf[coin] = msg.sender;
        emit Seated(coin, msg.sender);
    }

    /// How much of a slice the bonds of a coin have used up together, 1e18 for all of it. It grows back in ten minutes.
    struct Used {
        uint40 at;
        uint64 share;
    }

    mapping(address coin => Used) internal _used;

    function usedShare(address coin) external view returns (uint256) {
        Used memory u = _used[coin];
        uint256 back = ((block.timestamp - u.at) * 1e18) / 10 minutes;
        return u.share > back ? u.share - back : 0;
    }

    function noteShare(address coin, uint256 share) external {
        if (!isBond[msg.sender]) revert NotABond();
        _used[coin] = Used(uint40(block.timestamp), uint64(share < 1e18 ? share : 1e18));
    }

    function _make() internal returns (address bond) {
        bond = Clones.cloneDeterministic(body, bytes32(bonds.length));
        bonds.push(bond);
        isBond[bond] = true;
        _bondsBy[msg.sender].push(bond);
    }

    function bondCount() external view returns (uint256) {
        return bonds.length;
    }

    /// @notice Every bond a wallet opened, oldest first. The record belongs to the wallet, not to the coin.
    function bondsBy(address dev) external view returns (address[] memory) {
        return _bondsBy[dev];
    }
}
