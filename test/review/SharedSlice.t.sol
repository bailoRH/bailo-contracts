// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BondBase} from "../Bond.t.sol";
import {BailBond, Kind, Status, Terms} from "../../src/BailBond.sol";
import {MockCoin, MockCurve} from "../mocks/MockPons.sol";

/// The bonds of one coin share one slice in ten minutes. The factory keeps the count.
contract SharedSliceTest is BondBase {
    function _week(BailBond b) internal {
        for (uint256 i; i < 7; ++i) {
            vm.prank(dev);
            b.topUp{value: 1 ether}();
            _to(b.nextHearing());
            b.hear();
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
    }

    function _two(uint256 secondQueue) internal returns (BailBond a, BailBond b) {
        a = _launch(Kind.Buyback, 1 ether, 500, 0);
        MockCoin c = MockCoin(a.coin());
        _week(a);
        vm.startPrank(dev);
        a.claim();
        a.handBack();
        uint256 bag = c.balanceOf(dev);
        c.approve(address(factory), bag);
        b = BailBond(payable(factory.post(address(c), Terms(Kind.Show, 0), bag)));
        pons.transferCreatorFeeRecipient(address(c), address(b));
        vm.stopPrank();
        b.begin();
        b.feed{value: secondQueue}();
        skip(1 hours);
    }

    function test_fixed_twoBondsShareOneSlice() public {
        (BailBond a, BailBond b) = _two(5 ether);
        uint256 snap = vm.snapshotState();
        (uint256 full,) = a.burnSlice();
        vm.expectRevert(BailBond.NoMarket.selector); // nothing is left for a second bond in the same transaction
        b.burnSlice();
        vm.revertToState(snap);

        // at the edge of the ten minutes: no two whole slices a second apart
        a.burnSlice();
        skip(10 minutes - 1);
        (uint256 s1,) = b.burnSlice();
        skip(1);
        (uint256 s2,) = a.burnSlice();
        assertLt((s1 + s2) * 100, full * 102);
        assertLt(s2 * 100, full);
    }

    /// Dust in a second bond, called first every time, costs the real queue nothing.
    function test_fixed_dustCannotStallTheRealQueue() public {
        (BailBond a, BailBond b) = _two(1 ether);
        uint256 snap = vm.snapshotState();
        uint256 alone;
        for (uint256 i; i < 20; ++i) {
            (uint256 s,) = a.burnSlice();
            alone += s;
            skip(10 minutes);
        }
        vm.revertToState(snap);
        while (b.queue() > 1e9) {
            b.burnSlice();
            skip(10 minutes);
        }
        uint256 beside;
        for (uint256 i; i < 20; ++i) {
            b.feed{value: 1e9}();
            b.burnSlice();
            (uint256 s,) = a.burnSlice();
            beside += s;
            skip(10 minutes);
        }
        assertGt(beside * 1000, alone * 999);
    }

    /// One bond alone slices exactly as before, also right after the price fell by half.
    function test_fixed_oneBondAlone_asBefore() public {
        BailBond a = _launch(Kind.Show, 0, 500, 0);
        a.feed{value: 5 ether}();
        MockCurve curve = MockCurve(a.curve());
        address t = makeAddr("trader");
        vm.deal(t, 10 ether);
        vm.prank(t);
        curve.buy{value: 2 ether}(2 ether, 0, t);
        a.burnSlice();
        MockCoin c = curve.token();
        vm.startPrank(t);
        c.approve(address(curve), type(uint256).max);
        curve.sell(c.balanceOf(t), t);
        vm.stopPrank();
        vm.expectRevert(BailBond.TooSoon.selector);
        a.burnSlice();
        skip(10 minutes);
        (uint256 q,) = curve.getReserves();
        (uint256 s,) = a.burnSlice();
        assertEq(s, (q * 24) / 10_000, "a whole slice of what the market holds now");
        assertEq(factory.usedShare(address(c)), 1e18);
    }

    function test_fixed_onlyBondsReport() public {
        BailBond a = _launch(Kind.Show, 0, 500, 0);
        address c = a.coin();
        vm.prank(stranger);
        vm.expectRevert();
        factory.noteShare(c, 1e18);
    }
}
