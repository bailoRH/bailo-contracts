// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Answer, BailBond, Kind, Status} from "./BailBond.sol";
import {BailoFactory} from "./BailoFactory.sol";
import {ICoin, GraduationPhase} from "./interfaces/IPons.sol";

/// Everything a page shows about one bond, in one read.
struct Look {
    address bond;
    address coin;
    address dev;
    string name;
    string symbol;
    string logo;
    Status status;
    Kind kind;
    uint8 kept;
    uint8 strikes;
    uint16 round;
    bool signedIn; // Show up: the dev already signed in for the next hearing
    bool seated; // this is the coin's current bond
    uint256 openedAt;
    uint256 nextHearing;
    uint256 amount;
    uint256 bag;
    uint256 bagAtStart;
    uint256 cash;
    uint256 chest;
    uint256 feesIn;
    uint256 feesReady;
    uint256 feesLater;
    uint256 feesInCoin;
    uint256 spare;
    uint256 queue;
    uint256 dripLeft;
    uint256 owedEth;
    uint256 owedCoins;
    uint256 lastSlice;
    uint256 coinsBurned;
    uint256 ethBurned;
    uint256 supply;
    uint256 price; // wei for one whole coin, times 1e18
    uint256 depth;
    GraduationPhase phase;
    address recipient; // where the coin's creator fees go today
    address redirectTo; // a redirect the launchpad's owner has announced, or zero
    uint256 redirectAt;
}

/// @title  BailoLens
/// @notice Read-only views for the app, the badge and trading screens.
contract BailoLens {
    BailoFactory public immutable factory;

    constructor(address factory_) {
        factory = BailoFactory(factory_);
    }

    /// @notice One call for a trading screen: is this coin on bail, and when is it decided next? Status 0 means Bailo has
    ///         never held this coin.
    function statusOf(address coin)
        external
        view
        returns (Status status, uint256 nextHearing, uint256 bagLeft, Kind kind, uint256 amount, uint256 kept, uint256 strikes)
    {
        address bond = factory.bondOf(coin);
        if (bond == address(0)) return (Status.None, 0, 0, Kind.Show, 0, 0, 0);
        BailBond b = BailBond(payable(bond));
        return (b.status(), b.nextHearing(), b.bag(), b.kind(), b.amount(), b.kept(), b.strikes());
    }

    function look(address bond) public view returns (Look memory v) {
        BailBond b = BailBond(payable(bond));
        ICoin c = ICoin(b.coin());
        v.bond = bond;
        v.coin = address(c);
        v.dev = b.dev();
        v.name = c.name();
        v.symbol = c.symbol();
        v.logo = c.logo();
        v.status = b.status();
        v.kind = b.kind();
        v.kept = b.kept();
        v.strikes = b.strikes();
        v.round = b.round();
        v.signedIn = b.checkedIn(b.nextSignIn());
        v.seated = factory.bondOf(address(c)) == bond;
        v.openedAt = b.openedAt();
        v.nextHearing = b.nextHearing();
        v.amount = b.amount();
        _money(v, b);
        v.supply = c.totalSupply();
        (v.price, v.depth, v.phase, v.recipient) = b.marketNow();
        uint256 expiresAt;
        (v.redirectTo, v.redirectAt, expiresAt) = factory.pons().pendingCreatorFeeRecipient(address(c));
        if (block.timestamp > expiresAt) (v.redirectTo, v.redirectAt) = (address(0), 0);
    }

    function _money(Look memory v, BailBond b) internal view {
        v.bag = b.bag();
        v.bagAtStart = b.bagAtStart();
        v.cash = b.cash();
        v.chest = b.chest();
        v.feesIn = b.feesIn();
        (v.feesReady, v.feesLater, v.feesInCoin) = b.feesWaiting();
        v.spare = b.spare();
        v.queue = b.queue();
        v.dripLeft = b.dripLeft();
        v.owedEth = b.owedEth();
        v.owedCoins = b.owedCoins();
        v.lastSlice = b.lastSlice();
        v.coinsBurned = b.coinsBurned();
        v.ethBurned = b.ethBurned();
    }

    /// @notice Bonds `from` up to `from + count`, in the order they were made.
    function docket(uint256 from, uint256 count) external view returns (Look[] memory out) {
        uint256 total = factory.bondCount();
        if (from >= total) return out;
        if (count > total - from) count = total - from;
        out = new Look[](count);
        for (uint256 i; i < count; ++i) {
            out[i] = look(factory.bonds(from + i));
        }
    }

    function answersOf(address bond) external view returns (Answer[] memory) {
        return BailBond(payable(bond)).answers();
    }
}
