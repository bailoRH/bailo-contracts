// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BondBase} from "../Bond.t.sol";
import {BailBond, Kind, NewCoin, Status, Terms} from "../../src/BailBond.sol";
import {BailoFactory} from "../../src/BailoFactory.sol";
import {MockCoin, MockCurve, MockEscrow} from "../mocks/MockPons.sol";

/// Security review, December 2026, on the mock launchpad. `fixed_` was a finding and keeps it shut, `held_` is an attack that
/// never worked, `limit_` is something the contracts do not promise. The launchpad facts behind them are proved in
/// ReviewFork.t.sol.
contract ReviewMockTest is BondBase {
    // ───────────────────────────── hearings called late ─────────────────────────────

    /// Nobody called for four days. The fees waiting at the launchpad cover every one of those days. A stranger opens the
    /// escrow's own lock (everybody can: crediting is open) and calls the hearings from inside it. Only a wallet's own call
    /// may ever go on without the fees, so nothing is decided blind.
    function test_fixed_lateHearings_calledInsideAnEscrowClaim_areRefused() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0.7 ether);
        _quiet(b);
        _fees(b, 0.4 ether);
        _to(T0 + 4 days);
        BlindClerk s = new BlindClerk(b, pons.feeEscrow());
        vm.deal(address(s), 1);
        vm.prank(stranger, stranger);
        vm.expectRevert();
        s.strike(2);
        assertEq(b.answers().length, 0);
        for (uint256 i; i < 5; ++i) {
            vm.prank(stranger, stranger);
            assertTrue(b.hear(), "called normally, all five are kept");
        }
        assertEq(b.kept(), 5);
    }

    /// Before PATIENCE the same call is refused.
    function test_held_hearingInsideAnEscrowClaim_isRefusedForThreeDays() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        _fees(b, 0.4 ether);
        _to(T0 + 3 days - 1);
        BlindClerk s = new BlindClerk(b, pons.feeEscrow());
        vm.deal(address(s), 1);
        vm.expectRevert();
        s.strike(1);
    }

    /// Not promised: several hearings called on one day can fall differently than they would have one by one. Called on time
    /// the bond is Warned and alive, called one day late the same fees burn the bag, because the first late hearing draws on
    /// the fees of the day that would have been kept. This is why the keeper calls on the day.
    function test_limit_bunchedHearings_canBurnABagThatWouldHaveLived() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        uint256 snap = vm.snapshotState();

        // On time: missed, kept, missed.
        _fees(b, 0.02 ether);
        _to(T0);
        assertFalse(b.hear());
        _fees(b, 0.06 ether);
        _to(T0 + 1 days);
        assertTrue(b.hear());
        _fees(b, 0.02 ether);
        _to(T0 + 2 days);
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Warned), "alive");
        assertGt(b.bag(), 0);
        vm.revertToState(snap);

        // The same money on the same days. Only the first call came a day late.
        _fees(b, 0.02 ether);
        _to(T0);
        _fees(b, 0.06 ether);
        _to(T0 + 1 days);
        assertTrue(b.hear());
        assertFalse(b.hear());
        _fees(b, 0.02 ether);
        _to(T0 + 2 days);
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Burned), "burned");
    }

    /// Lateness counts by the second. A hearing called 23:59:59 late judges half of what came in, and the next one finds the
    /// other half: both are kept, as they would have been on time.
    function test_fixed_aHearingAlmostADayLate_leavesTheNextDaysFees() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        _fees(b, 0.06 ether);
        _to(T0);
        _fees(b, 0.06 ether);
        _to(T0 + 1 days - 1);
        assertTrue(b.hear());
        assertApproxEqRel(b.feesIn(), 0.06 ether, 1e14, "the other half waits");
        _to(T0 + 1 days);
        assertTrue(b.hear());
        assertEq(b.strikes(), 0);
    }

    /// The same on a miss: what burns is one day's part, not everything that came in until somebody called.
    function test_fixed_aMissCalledAlmostADayLate_burnsOnePart() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        _quiet(b);
        _fees(b, 0.02 ether);
        _to(T0);
        _signIn(b);
        _fees(b, 0.5 ether);
        _to(T0 + 1 days - 1);
        assertFalse(b.hear());
        assertApproxEqRel(b.queue(), 0.26 ether, 1e14);
        _to(T0 + 1 days);
        assertTrue(b.hear());
        assertApproxEqRel(b.owedEth(), 0.234 ether, 1e14, "the kept day pays the dev, less the cut");
    }

    // ───────────────────────────── money filed under the wrong name ─────────────────────────────

    /// While Free every creator fee is the dev's, without a cut, also the ones still waiting at the launchpad when the dev
    /// posts bail again.
    function test_fixed_renew_feesOfTheFreeTimeStayTheDevs() public {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        MockCoin c = MockCoin(b.coin());
        _quiet(b);
        for (uint256 i; i < 7; ++i) {
            _signIn(b);
            _to(b.nextHearing());
            b.hear();
        }
        _fees(b, 1 ether); // earned while Free
        vm.startPrank(dev);
        b.claim();
        c.approve(address(b), type(uint256).max);
        b.renew(3e25, Terms(Kind.Show, 0));
        vm.stopPrank();
        assertEq(b.owedEth(), 1 ether);
        assertEq(b.feesIn(), 0);
        _to(b.nextHearing());
        assertFalse(b.hear());
        assertEq(b.queue(), 0, "a miss of the new round burns nothing of it");
        assertEq(b.owedEth(), 1 ether);
    }

    /// Crediting the escrow is open to everybody, so a gift can be filed as a creator fee. It only ever helps the coin.
    function test_limit_anyoneCanCreditTheBondThroughTheEscrow_andItCountsAsFees() public {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        _quiet(b);
        MockEscrow e = pons.feeEscrow();
        vm.prank(stranger);
        e.credit{value: 0.05 ether}(address(b));
        _to(T0);
        assertTrue(b.hear(), "kept with a stranger's money");
        assertEq(b.answers()[0].fees, 0.05 ether, "and the record calls it fees");
    }

    /// The former chest leaves in thirty daily parts and keeps its own calendar when a later round had no chest.
    function test_fixed_renewing_leavesTheOldChestOnItsCalendar() public {
        BailBond b = _launch(Kind.Chest, 0.03 ether, 500, 0);
        MockCoin c = MockCoin(b.coin());
        _quiet(b);
        for (uint256 i; i < 7; ++i) {
            _fees(b, 0.03 ether);
            _to(b.nextHearing());
            b.hear();
        }
        uint256 freed = b.dripAt();
        vm.startPrank(dev);
        b.claim();
        c.approve(address(b), type(uint256).max);
        b.renew(3e25, Terms(Kind.Show, 0));
        vm.stopPrank();
        for (uint256 i; i < 7; ++i) {
            _signIn(b);
            _to(b.nextHearing());
            b.hear();
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
        _to(freed + 30 days);
        b.burnSlice();
        assertEq(b.dripLeft(), 0, "all of it is in the queue after thirty days");
    }

    // ───────────────────────────── a dev that is a contract ─────────────────────────────

    /// The bond pays a dev in three places: the change of a launch, `claim` and `takeTopUp`. A dev with code tries everything
    /// from inside each of them.
    function test_held_aDevWithCode_getsNothingFromInsideAPayment() public {
        SlyDev d = new SlyDev(factory);
        vm.deal(address(d), 20 ether);
        BailBond b = d.launch(_coin(0), Terms(Kind.Buyback, 0.05 ether));
        assertEq(d.calls(), 13, "tried from inside the launch");
        assertEq(d.worked(), 0);
        d.topUp(b, 1 ether);
        _fees(b, 0.2 ether);
        _to(T0);
        assertTrue(b.hear());
        d.claim(b);
        assertEq(d.calls(), 13 + 11, "and from inside a claim");
        d.takeTopUp(b, 0.1 ether);
        assertEq(d.calls(), 13 + 11 + 11, "and from inside a top-up on its way back");
        assertEq(d.worked(), 0);
        assertEq(address(b).balance, _money(b));
    }

    /// The three percent ceiling on the creator tax holds for coins that already trade, too.
    function test_fixed_existingCoin_withATenPercentTax_isRefused() public {
        (address coin,) = _ponsLaunch(1000);
        MockCurve curve = MockCurve(pons.getLaunchedToken(coin).curve);
        vm.startPrank(dev);
        curve.buy{value: 0.3 ether}(0.3 ether, 0, dev);
        MockCoin(coin).approve(address(factory), 5e25);
        vm.expectRevert(BailBond.BadTax.selector);
        factory.post(coin, Terms(Kind.Show, 0), 5e25);
        vm.stopPrank();
    }

    function _ponsLaunch(uint16 tax) internal returns (address coin, address curve) {
        TokenParamsMaker m = new TokenParamsMaker();
        uint256 fee = pons.launchFee();
        vm.prank(dev);
        (coin, curve) = pons.launchToken{value: fee}(m.make(dev, tax), 0, address(0), new address[](0));
    }
}

import {Socials, TokenParams} from "../../src/interfaces/IPons.sol";

contract TokenParamsMaker {
    function make(address to, uint16 tax) external pure returns (TokenParams memory p) {
        (p.name, p.symbol, p.creatorFeeRecipient, p.creatorTaxBps) = ("Older coin", "OLDER", to, tax);
        p.socials = Socials("", "", "", "", "");
    }
}

/// Holds the escrow's lock open by claiming one wei of its own, and calls hearings from inside the payout.
contract BlindClerk {
    BailBond immutable b;
    MockEscrow immutable e;
    uint256 times;

    constructor(BailBond b_, MockEscrow e_) {
        (b, e) = (b_, e_);
    }

    function strike(uint256 n) external {
        times = n;
        e.credit{value: 1}(address(this));
        e.claim();
    }

    receive() external payable {
        for (uint256 i; i < times; ++i) {
            b.hear();
        }
    }
}

/// A dev with code, as a contract or as an EIP-7702 wallet.
contract SlyDev {
    BailoFactory immutable f;
    uint256 public calls;
    uint256 public worked;
    bool launching;

    constructor(BailoFactory f_) {
        f = f_;
    }

    function launch(NewCoin calldata c, Terms calldata t) external returns (BailBond) {
        launching = true;
        (, address bond) = f.launch{value: 5 ether}(c, t, 500, 0);
        launching = false;
        return BailBond(payable(bond));
    }

    function topUp(BailBond b, uint256 v) external {
        b.topUp{value: v}();
    }

    function claim(BailBond b) external {
        b.claim();
    }

    function takeTopUp(BailBond b, uint256 v) external {
        b.takeTopUp(v);
    }

    receive() external payable {
        address b = msg.sender;
        if (launching) {
            NewCoin memory c;
            (c.name, c.symbol) = ("Second", "TWO");
            _try(address(f), 1 ether, abi.encodeCall(BailoFactory.launch, (c, Terms(Kind.Show, 0), 300, 0)));
            _try(
                address(f),
                0,
                abi.encodeCall(BailoFactory.post, (BailBond(payable(b)).coin(), Terms(Kind.Show, 0), 3e25))
            );
        }
        _try(b, 0, abi.encodeCall(BailBond.claim, ()));
        _try(b, 0, abi.encodeCall(BailBond.takeTopUp, (0)));
        _try(b, 1, abi.encodeCall(BailBond.topUp, ()));
        _try(b, 1, abi.encodeCall(BailBond.feed, ()));
        _try(b, 0, abi.encodeCall(BailBond.hear, ()));
        _try(b, 0, abi.encodeCall(BailBond.sweep, ()));
        _try(b, 0, abi.encodeCall(BailBond.burnSlice, ()));
        _try(b, 0, abi.encodeCall(BailBond.begin, ()));
        _try(b, 0, abi.encodeCall(BailBond.callOff, ()));
        _try(b, 0, abi.encodeCall(BailBond.handBack, ()));
        _try(b, 0, abi.encodeCall(BailBond.renew, (3e25, Terms(Kind.Show, 0))));
    }

    function _try(address to, uint256 value, bytes memory data) internal {
        ++calls;
        (bool ok,) = to.call{value: value}(data);
        if (ok) ++worked;
    }
}
