// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Answer, BailBond, Kind, NewCoin, Status, Terms} from "../src/BailBond.sol";
import {BailoFactory} from "../src/BailoFactory.sol";
import {BailoLens, Look} from "../src/BailoLens.sol";
import {BailoTreasury} from "../src/BailoTreasury.sol";
import {GraduationPhase} from "../src/interfaces/IPons.sol";
import {MockCoin, MockCurve, MockEscrow, MockPons} from "./mocks/MockPons.sol";

/// Time moves with `skip` and `_to`, never with `vm.warp(block.timestamp + x)`: the IR pipeline reuses the first read of
/// `block.timestamp` inside a function.
abstract contract BondBase is Test {
    MockPons pons;
    BailoFactory factory;
    BailoLens lens;
    BailoTreasury treasury;
    address dev = makeAddr("dev");
    address stranger = makeAddr("stranger");
    address operations = makeAddr("operations");

    /// 24 December 2026, 14:00 UTC
    uint256 constant T0 = 1798120800;

    function setUp() public virtual {
        vm.warp(T0 - 13 hours); // the first hearing is T0
        pons = new MockPons();
        factory = new BailoFactory(address(pons), address(0xbeef), address(0xf00d), operations);
        lens = new BailoLens(address(factory));
        treasury = factory.treasury();
        vm.deal(dev, 1000 ether);
        vm.deal(stranger, 1000 ether);
        vm.deal(address(this), 1000 ether);
    }

    function _coin(uint16 tax) internal pure returns (NewCoin memory c) {
        (c.name, c.symbol, c.taxBps) = ("Plain", "PLAIN", tax);
    }

    function _launch(Kind kind, uint128 amount, uint256 bagBps, uint256 cash) internal returns (BailBond b) {
        vm.prank(dev);
        (, address bond) = factory.launch{value: 5 ether}(_coin(0), Terms(kind, amount), bagBps, cash);
        b = BailBond(payable(bond));
    }

    /// Fees reach the curve the way trades leave them: waiting there until somebody collects.
    function _fees(BailBond b, uint256 value) internal {
        MockCurve(b.curve()).addFees{value: value}();
    }

    /// The bag was bought on a curve that charges a fee, so a fresh bond already has fees waiting. Clears them.
    function _quiet(BailBond b) internal {
        MockCurve c = MockCurve(b.curve());
        vm.prank(address(b));
        c.sweepFees(0);
        MockEscrow e = pons.feeEscrow();
        vm.prank(address(b));
        e.claim();
        vm.deal(address(b), _money(b)); // taken out again: nobody's money would otherwise burn
    }

    function _to(uint256 when) internal {
        vm.warp(when);
    }

    function _signIn(BailBond b) internal {
        vm.prank(dev);
        b.checkIn();
    }

    function _money(BailBond b) internal view returns (uint256) {
        return b.feesIn() + b.spare() + b.cash() + b.chest() + b.dripLeft() + b.queue() + b.owedEth();
    }
}

contract BondTest is BondBase {
    // ───────────────────────────── opening ─────────────────────────────

    function test_launch_putsBagInBond_andReturnsTheRest() public {
        uint256 before = dev.balance;
        BailBond b = _launch(Kind.Show, 0, 500, 0.2 ether);
        MockCoin c = MockCoin(b.coin());
        assertGe(b.bag(), 5e25, "five percent");
        assertLt(b.bag(), 5e25 + 1e9, "and not a crumb more");
        assertEq(c.balanceOf(address(b)), b.bag());
        assertEq(c.balanceOf(dev), 0, "the bag never touches the dev");
        assertEq(b.cash(), 0.2 ether);
        assertEq(uint8(b.status()), uint8(Status.Bail));
        // 0.0893 ETH for a 5% bag, 0.0005 to the launchpad, 0.2 cash.
        assertApproxEqAbs(before - dev.balance, 0.2 ether + 0.0898146 ether, 1e13);
        assertEq(factory.bondOf(address(c)), address(b));
        assertEq(factory.bondsBy(dev).length, 1);
        assertEq(b.nextHearing(), T0);
    }

    function testFuzz_firstHearing_isFirst14UtcAtLeast12hAway(uint32 offset) public {
        uint256 opened = T0 + offset;
        _to(opened);
        BailBond b = _launch(Kind.Show, 0, 300, 0);
        uint256 h = b.nextHearing();
        assertEq(h % 1 days, 14 hours);
        assertGe(h, opened + 12 hours);
        assertLt(h, opened + 36 hours);
    }

    function test_opening_refusals() public {
        NewCoin memory c = _coin(0);
        vm.startPrank(dev);
        vm.expectRevert(BailBond.BadBag.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Show, 0), 299, 0);
        vm.expectRevert(BailBond.BadBag.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Show, 0), 1001, 0);
        vm.expectRevert(BailBond.TooMuchCash.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Show, 0), 500, 1 ether + 1);
        vm.expectRevert(BailBond.BadPromise.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Buyback, 0.01 ether - 1), 500, 0);
        vm.expectRevert(BailBond.BadPromise.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Show, 1), 500, 0);
        vm.expectRevert(BailBond.NotEnoughEth.selector);
        factory.launch{value: 0.08 ether}(c, Terms(Kind.Show, 0), 500, 0);
        c.taxBps = 301;
        vm.expectRevert(BailBond.BadTax.selector);
        factory.launch{value: 5 ether}(c, Terms(Kind.Show, 0), 500, 0);
        vm.stopPrank();
        BailBond body = BailBond(payable(factory.body()));
        vm.expectRevert(BailBond.OnlyFactory.selector);
        body.launch(c, Terms(Kind.Show, 0), 500, 0, dev);
    }

    // ───────────────────────────── the worked example of the docs ─────────────────────────────

    /// The table on the docs page: Buy back 0.05 ETH, one slow day, ETH at $1,530.
    function test_docsExample_hearingByHearing() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        uint256[8] memory usd = [uint256(310), 260, 40, 190, 240, 280, 220, 260];
        uint256[8] memory queueCents = [uint256(7650), 7650, 4000, 7650, 7650, 7650, 7650, 7650];
        uint256[8] memory devUsd = [uint256(210), 165, 0, 102, 147, 183, 129, 165];
        uint256[8] memory back = [uint256(1), 2, 2, 3, 4, 5, 6, 7];
        uint256 lastQueue;
        uint256 lastOwed;
        for (uint256 i; i < 8; ++i) {
            _fees(b, (usd[i] * 1 ether) / 1530);
            _to(T0 + i * 1 days);
            bool kept = b.hear();
            assertEq(kept, i != 2);
            assertApproxEqAbs(((b.queue() - lastQueue) * 153_000) / 1 ether, queueCents[i], 1, "burn queue");
            assertApproxEqAbs(((b.owedEth() - lastOwed) * 1530 + 0.5 ether) / 1 ether, devUsd[i], 1, "dev gets");
            assertEq(b.kept(), back[i], "bag back");
            (lastQueue, lastOwed) = (b.queue(), b.owedEth());
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
        assertApproxEqAbs((address(treasury).balance * 1530) / 1 ether, 122, 1, "to Bailo");
        assertEq(b.bag(), 0);
        assertEq(MockCoin(b.coin()).balanceOf(address(b)), b.owedCoins());
        assertEq(address(b).balance, _money(b), "every wei is accounted for");
        Answer[] memory a = b.answers();
        assertEq(a.length, 8);
        assertFalse(a[2].kept);
        assertEq(a[7].clerk, address(this));
    }

    // ───────────────────────────── show up ─────────────────────────────

    function test_twoMisses_burnExactlyTheBagThatWasLeft() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0.7 ether);
        MockCoin c = MockCoin(b.coin());
        _signIn(b);
        _to(T0);
        assertTrue(b.hear());
        _signIn(b);
        _to(T0 + 1 days);
        assertTrue(b.hear());
        _to(T0 + 2 days);
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Warned));
        uint256 left = b.bag();
        uint256 supply = c.totalSupply();
        vm.prank(dev);
        b.topUp{value: 0.3 ether}();
        uint256 owed = b.owedEth();
        uint256 cash = b.cash();
        uint256 queue = b.queue();
        _to(T0 + 3 days);
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Burned));
        assertEq(supply - c.totalSupply(), left, "supply falls by exactly the bag that was left");
        assertApproxEqAbs((left * 7) / 5, 5e25, 1e9, "five sevenths of the bag");
        assertEq(b.queue() - queue, cash, "cash joins the burn queue");
        assertEq(b.owedEth() - owed, 0.3 ether, "the unused top-up goes back");
        vm.expectRevert(BailBond.NotOnBail.selector);
        b.hear();
        // Every later fee burns.
        _fees(b, 1 ether);
        queue = b.queue();
        b.sweep();
        assertEq(b.queue() - queue, 1 ether);
    }

    function test_missKeepMissKeep_isNeverBurned() public {
        BailBond b = _launch(Kind.Show, 0, 1000, 0);
        for (uint256 i; i < 14; ++i) {
            if (i % 2 == 1) _signIn(b);
            _to(T0 + i * 1 days);
            assertEq(b.hear(), i % 2 == 1);
            assertTrue(b.status() != Status.Burned);
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
        assertEq(b.answers().length, 14);
    }

    /// Nobody called for five days. The sign-ins were stored per day, so the late calls find them.
    function test_lateCalls_neverHurtADevWhoSignedIn() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        for (uint256 i; i < 5; ++i) {
            if (i != 0) _to(T0 + (i - 1) * 1 days + 1);
            _signIn(b);
            vm.expectRevert(BailBond.AlreadyCheckedIn.selector);
            vm.prank(dev);
            b.checkIn();
        }
        _to(T0 + 4 days + 5 hours);
        for (uint256 i; i < 5; ++i) {
            assertTrue(b.hear());
        }
        assertEq(b.kept(), 5);
        vm.expectRevert(BailBond.TooEarly.selector);
        b.hear();
    }

    /// A money promise whose fees covered every day, called three days late in one go: kept three times.
    function test_lateCalls_neverHurtAMoneyPromise() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        _fees(b, 0.3 ether);
        _to(T0 + 2 days + 1);
        for (uint256 i; i < 3; ++i) {
            assertTrue(b.hear());
        }
        assertEq(b.queue(), 0.15 ether);
        assertApproxEqRel(b.owedEth(), 0.135 ether, 1e13, "three times 0.05 left, less a tenth");
        assertApproxEqRel(address(treasury).balance, 0.015 ether, 1e13);
        assertLt(b.feesIn(), 1e13, "one second's worth waits for the next hearing");
        assertEq(b.owedEth() + address(treasury).balance + b.feesIn() + b.queue(), 0.3 ether);
    }

    /// Fees cover two of three late hearings. The third is missed and the coin is Warned, not Burned.
    function test_lateCalls_drawOnAllTheFeesThatCameIn() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        _fees(b, 0.1 ether);
        _to(T0 + 2 days + 1);
        assertTrue(b.hear());
        assertTrue(b.hear());
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Warned));
    }

    // ───────────────────────────── money promises ─────────────────────────────

    function test_topUp_coversAHearingWithNoFees() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        vm.prank(dev);
        b.topUp{value: 0.12 ether}();
        _to(T0);
        assertTrue(b.hear());
        assertEq(b.queue(), 0.05 ether);
        assertEq(b.spare(), 0.07 ether);
        assertEq(address(treasury).balance, 0, "a top-up is not a fee");
        vm.prank(dev);
        b.takeTopUp(0.03 ether);
        assertEq(b.spare(), 0.04 ether);
        _to(T0 + 1 days);
        assertFalse(b.hear(), "0.04 is not 0.05");
        assertEq(b.spare(), 0.04 ether, "a miss leaves the top-up alone");
        vm.prank(dev);
        vm.expectRevert(BailBond.BadPromise.selector);
        b.raisePromise(0.05 ether);
        vm.prank(dev);
        b.raisePromise(0.06 ether);
        assertEq(b.amount(), 0.06 ether);
    }

    function test_chest_burnedJoinsTheQueue() public {
        BailBond b = _launch(Kind.Chest, 0.02 ether, 500, 0);
        _quiet(b);
        _fees(b, 0.02 ether);
        _to(T0);
        assertTrue(b.hear());
        assertEq(b.chest(), 0.02 ether);
        assertEq(b.queue(), 0);
        _to(T0 + 2 days);
        b.hear();
        b.hear();
        assertEq(uint8(b.status()), uint8(Status.Burned));
        assertEq(b.queue(), 0.02 ether);
        assertEq(b.chest(), 0);
    }

    function test_chest_freeLeavesInThirtyDailyParts() public {
        BailBond b = _launch(Kind.Chest, 0.03 ether, 500, 0);
        _quiet(b);
        _free(b, 0.03 ether);
        assertEq(b.chest(), 0);
        assertEq(b.dripLeft(), 0.21 ether);
        uint256 freed = T0 + 6 days;
        vm.expectRevert(BailBond.NothingToBurn.selector);
        b.burnSlice();
        _to(freed + 1 days);
        b.burnSlice();
        assertEq(b.dripLeft(), 0.203 ether, "one thirtieth a day");
        _to(freed + 10 days);
        b.burnSlice();
        assertApproxEqAbs(b.dripLeft(), 0.14 ether, 30);
        _to(freed + 31 days);
        b.burnSlice();
        assertEq(b.dripLeft(), 0);
        assertEq(b.dripParts(), 0);
        for (uint256 i; i < 200 && b.queue() != 0; ++i) {
            skip(10 minutes);
            b.burnSlice();
        }
        assertEq(b.queue(), 0);
        assertApproxEqAbs(b.ethBurned(), 0.21 ether, 1);
    }

    function _free(BailBond b, uint256 eachDay) internal {
        for (uint256 i; i < 7; ++i) {
            if (b.kind() == Kind.Show) _signIn(b);
            else _fees(b, eachDay);
            _to(b.nextHearing());
            assertTrue(b.hear());
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
    }

    // ───────────────────────────── after the week ─────────────────────────────

    function test_free_claimHandBackAndRenew() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0.7 ether);
        MockCoin c = MockCoin(b.coin());
        _quiet(b);
        _free(b, 0);
        assertApproxEqAbs(b.owedCoins(), 5e25, 1e9);
        assertEq(b.owedEth(), 0.7 ether, "all of the cash");
        vm.expectRevert(BailBond.OnlyDev.selector);
        b.claim();
        vm.prank(dev);
        b.claim();
        assertApproxEqAbs(c.balanceOf(dev), 5e25, 1e9);

        // Fees while Free pass on, with no cut.
        uint256 cut = address(treasury).balance;
        _fees(b, 1 ether);
        b.sweep();
        assertEq(b.owedEth(), 1 ether);
        assertEq(address(treasury).balance, cut);

        // Again.
        vm.startPrank(dev);
        c.approve(address(b), type(uint256).max);
        vm.expectRevert(BailBond.BadBag.selector);
        b.renew(1e25, Terms(Kind.Show, 0));
        b.renew(4e25, Terms(Kind.Buyback, 0.01 ether));
        vm.stopPrank();
        assertEq(b.round(), 2);
        assertEq(uint8(b.status()), uint8(Status.Bail));
        assertEq(b.kept(), 0);
        _fees(b, 0.07 ether);
        _to(b.nextHearing());
        b.hear();
        _free2(b);
        vm.prank(dev);
        b.handBack();
        assertEq(uint8(b.status()), uint8(Status.Closed));
        assertEq(pons.getLaunchedToken(address(c)).creatorFeeRecipient, dev);
        vm.prank(dev);
        b.claim();
        assertEq(c.balanceOf(address(b)), 0);
    }

    function _free2(BailBond b) internal {
        while (b.status() == Status.Bail) {
            _fees(b, 0.01 ether);
            _to(b.nextHearing());
            assertTrue(b.hear());
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
    }

    // ───────────────────────────── a coin that already trades ─────────────────────────────

    function _oldCoin(address owner) internal returns (MockCoin c, MockCurve curve) {
        BailBond b = _launch(Kind.Show, 0, 1000, 0);
        c = MockCoin(b.coin());
        curve = MockCurve(b.curve());
        // Turn it into a coin Bailo has never seen: the stream belongs to `owner`, who holds 10%.
        vm.prank(address(b));
        pons.transferCreatorFeeRecipient(address(c), owner);
        vm.prank(address(b));
        c.transfer(owner, 9e25);
        vm.store(address(factory), keccak256(abi.encode(address(c), uint256(2))), bytes32(0));
        assertEq(factory.bondOf(address(c)), address(0), "bondOf sits in slot 2");
    }

    function test_existingCoin_joins() public {
        (MockCoin c,) = _oldCoin(dev);
        vm.startPrank(dev);
        c.approve(address(factory), 5e25);
        BailBond b = BailBond(payable(factory.post{value: 0.1 ether}(address(c), Terms(Kind.Show, 0), 5e25)));
        assertEq(uint8(b.status()), uint8(Status.Opening));
        vm.expectRevert(BailBond.FeesNotRouted.selector);
        b.begin();
        pons.setBuybackEnabled(address(c), true);
        pons.transferCreatorFeeRecipient(address(c), address(b));
        vm.stopPrank();
        pons.announceRedirect(address(c), stranger);
        vm.expectRevert(BailBond.RedirectWaiting.selector);
        b.begin();
        skip(11 days); // the announcement has run out
        b.begin();
        assertEq(uint8(b.status()), uint8(Status.Bail));
        assertFalse(pons.getLaunchedToken(address(c)).buybackEnabled, "the launchpad's own buy-and-lock is switched off");
        assertEq(factory.bondOf(address(c)), address(b));
        assertEq(b.bag(), 5e25);
        assertEq(b.cash(), 0.1 ether);
        // The coin has a bond now.
        vm.expectRevert(BailBond.WrongStatus.selector);
        b.begin();
    }

    function test_existingCoin_callOffGivesEverythingBack() public {
        (MockCoin c, MockCurve curve) = _oldCoin(dev);
        uint256 coins = c.balanceOf(dev);
        vm.startPrank(dev);
        c.approve(address(factory), 5e25);
        BailBond b = BailBond(payable(factory.post{value: 0.1 ether}(address(c), Terms(Kind.Show, 0), 5e25)));
        pons.transferCreatorFeeRecipient(address(c), address(b));
        vm.stopPrank();
        curve.addFees{value: 0.2 ether}();
        vm.expectRevert(BailBond.OnlyDev.selector);
        b.callOff();
        vm.startPrank(dev);
        b.callOff();
        uint256 eth = dev.balance;
        b.claim();
        vm.stopPrank();
        assertEq(c.balanceOf(dev), coins);
        assertGe(dev.balance - eth, 0.3 ether);
        assertEq(pons.getLaunchedToken(address(c)).creatorFeeRecipient, dev);
        assertEq(uint8(b.status()), uint8(Status.Closed));
    }

    function test_existingCoin_refusals() public {
        (MockCoin c,) = _oldCoin(dev);
        vm.expectRevert(BailoFactory.NotFeeRecipient.selector);
        vm.prank(stranger);
        factory.post(address(c), Terms(Kind.Show, 0), 5e25);
        vm.expectRevert(BailoFactory.NotAPonsCoin.selector);
        vm.prank(dev);
        factory.post(address(0x1234), Terms(Kind.Show, 0), 5e25);
        vm.expectRevert(BailoFactory.NotABond.selector);
        factory.seat(address(c));
    }

    // ───────────────────────────── someone tries to cheat ─────────────────────────────

    /// The hearing called from inside a sale, while the curve is locked. Without the refusal the bond would count no
    /// fees and record a miss for a dev whose fees cover the promise three times over.
    function test_hearingInsideATrade_isRefused() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        MockCurve curve = MockCurve(b.curve());
        Spoiler s = new Spoiler(b, curve);
        vm.deal(address(s), 1 ether);
        s.load();
        _fees(b, 0.15 ether);
        _to(T0);
        s.strike();
        assertTrue(s.tried(), "the hearing was attempted inside the trade");
        assertFalse(s.worked(), "and refused");
        assertEq(b.answers().length, 0);
        assertTrue(b.hear(), "called normally, the promise is kept");
    }

    /// A launchpad that is broken for good cannot hold the bag for ever.
    function test_brokenLaunchpad_hearingWaitsThreeDays() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        for (uint256 i; i < 3; ++i) {
            if (i != 0) _to(T0 + (i - 1) * 1 days + 1);
            _signIn(b);
        }
        pons.feeEscrow().setBroken(true);
        _to(T0 + 2 days);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
        _to(T0 + 3 days);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear(); // a contract calls: it could be sitting inside the launchpad's lock
        vm.prank(stranger, stranger);
        assertTrue(b.hear(), "a wallet's own call may go on without the launchpad");
    }

    function test_strangers_canDoNothingWithTheMoney() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0.5 ether);
        vm.startPrank(stranger);
        bytes4 no = BailBond.OnlyDev.selector;
        vm.expectRevert(no);
        b.checkIn();
        vm.expectRevert(no);
        b.topUp{value: 1}();
        vm.expectRevert(no);
        b.takeTopUp(0);
        vm.expectRevert(no);
        b.raisePromise(1 ether);
        vm.expectRevert(no);
        b.claim();
        vm.expectRevert(no);
        b.renew(1, Terms(Kind.Show, 0));
        vm.expectRevert(no);
        b.handBack();
        vm.expectRevert(no);
        b.callOff();
        (bool ok,) = address(b).call{value: 1 ether}("");
        assertFalse(ok, "plain ETH is not taken");
        vm.stopPrank();
        vm.expectRevert(BailBond.WrongStatus.selector);
        vm.prank(dev);
        b.handBack();
    }

    function test_strayCoinsAndEth_burn() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        MockCoin c = MockCoin(b.coin());
        MockCurve curve = MockCurve(b.curve());
        vm.startPrank(stranger);
        curve.buy{value: 0.1 ether}(0.1 ether, 0, stranger);
        uint256 gift = c.balanceOf(stranger);
        c.transfer(address(b), gift);
        vm.stopPrank();
        new Forcer{value: 0.001 ether}(address(b));
        assertEq(b.feesIn(), 0, "forced ETH is not a fee");
        b.burnSlice();
        assertEq(b.ethBurned() + b.queue(), 0.001 ether);
        uint256 supply = c.totalSupply();
        uint256 bag = b.bag();
        _to(T0 + 1 days);
        b.hear();
        b.hear();
        assertEq(supply - c.totalSupply(), bag + gift);
    }

    function test_burnSlice_isSmallAndSpacedOut() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        MockCoin c = MockCoin(b.coin());
        b.feed{value: 1 ether}();
        (uint256 p0, uint256 depth,,) = b.marketNow();
        uint256 supply = c.totalSupply();
        (uint256 spent, uint256 coins) = b.burnSlice();
        (uint256 p1,,,) = b.marketNow();
        assertEq(spent, (depth * 24) / 10_000);
        assertLt(p1, (p0 * 1005) / 1000, "under half a percent");
        assertEq(supply - c.totalSupply(), coins);
        assertEq(b.queue(), 1 ether - spent);
        vm.expectRevert(BailBond.TooSoon.selector);
        b.burnSlice();
        skip(10 minutes);
        b.burnSlice();
        assertEq(b.sliceCount(), 2);
        assertEq(b.lastSlices(9)[1].spent, spent);
        // Between curve and pool the queue waits.
        pons.setPhase(address(c), GraduationPhase.Swept);
        skip(10 minutes);
        vm.expectRevert(BailBond.NoMarket.selector);
        b.burnSlice();
    }

    // ───────────────────────────── redirect, treasury, lens ─────────────────────────────

    function test_redirect_leavesTheBagOnBail() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        _quiet(b);
        address coin = b.coin();
        pons.announceRedirect(coin, stranger);
        Look memory v = lens.look(address(b));
        assertEq(v.redirectTo, stranger);
        _to(T0 + 2 days + 11 hours);
        pons.executeRedirect(coin);
        _fees(b, 1 ether);
        b.hear();
        assertEq(b.feesIn(), 0, "the stream is gone");
        assertGt(b.bag(), 0, "the bag is not");
        v = lens.look(address(b));
        assertEq(v.recipient, stranger);
        assertEq(v.feesReady, 0);
    }

    function test_treasury_halfCanOnlyBurnBail() public {
        BailBond a = _launch(Kind.Show, 0, 500, 0);
        BailBond bail = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(a);
        _fees(a, 1 ether);
        _signIn(a);
        _to(T0);
        a.hear();
        assertEq(address(treasury).balance, 0.1 ether);
        vm.expectRevert(BailoTreasury.NotOnBail.selector);
        treasury.burnShare();
        address coin = bail.coin();
        vm.expectRevert(BailoTreasury.OnlyDeployer.selector);
        vm.prank(stranger);
        treasury.nameBail(coin);
        vm.expectRevert(BailoTreasury.NotOnBail.selector);
        treasury.nameBail(address(0x1234));
        treasury.nameBail(coin);
        vm.expectRevert(BailoTreasury.AlreadyNamed.selector);
        treasury.nameBail(coin);
        uint256 q = bail.queue();
        treasury.burnShare();
        assertEq(bail.queue() - q, 0.05 ether);
        treasury.payOperations();
        assertEq(operations.balance, 0.05 ether);
        assertEq(address(treasury).balance, 0);
        vm.expectRevert(BailoTreasury.NothingHere.selector);
        treasury.payOperations();
        (,, uint256 total) = treasury.shares();
        assertEq(total, 0.1 ether);
    }

    function test_twoBonds_notOneWeiCrosses() public {
        BailBond a = _launch(Kind.Show, 0, 500, 0);
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        _quiet(a);
        _quiet(b);
        _fees(a, 0.4 ether);
        _fees(b, 0.1 ether);
        a.sweep();
        assertEq(a.feesIn(), 0.4 ether);
        assertEq(b.feesIn(), 0);
        b.sweep();
        assertEq(b.feesIn(), 0.1 ether);
        assertEq(a.feesIn(), 0.4 ether);
        (Status s, uint256 next, uint256 bag,,,,) = lens.statusOf(a.coin());
        assertEq(uint8(s), uint8(Status.Bail));
        assertEq(next, T0);
        assertEq(bag, a.bag());
        assertEq(lens.docket(0, 50).length, 2);
        assertEq(lens.docket(1, 50)[0].bond, address(b));
        assertEq(lens.docket(5, 50).length, 0);
    }
}

/// Buys coins, sells them again, and calls the hearing from inside the payout.
contract Spoiler {
    BailBond b;
    MockCurve curve;
    bool public tried;
    bool public worked;

    constructor(BailBond b_, MockCurve c_) {
        (b, curve) = (b_, c_);
    }

    function load() external {
        curve.buy{value: 0.1 ether}(0.1 ether, 0, address(this));
        curve.token().approve(address(curve), type(uint256).max);
    }

    function strike() external {
        curve.sell(curve.token().balanceOf(address(this)), address(this));
    }

    receive() external payable {
        tried = true;
        try b.hear() {
            worked = true;
        } catch {}
    }
}

contract Forcer {
    constructor(address to) payable {
        selfdestruct(payable(to));
    }
}
