// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Answer, BailBond, Kind, Status, Terms} from "../src/BailBond.sol";
import {BailoFactory} from "../src/BailoFactory.sol";
import {BondBase} from "./Bond.t.sol";
import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {GraduationPhase} from "../src/interfaces/IPons.sol";
import {MockCoin, MockCurve, MockPons} from "./mocks/MockPons.sol";

/// Plays the dev, the clerk, the trader and the stranger in any order, and keeps its own books on the side.
contract Handler is CommonBase, StdCheats, StdUtils {
    BailBond[3] public b;
    MockPons pons;
    address public dev;
    address treasury;

    mapping(address => uint256) public inEth; // everything a bond ever took in
    mapping(address => uint256) public outEth; // everything it ever paid out
    mapping(address => uint256) public committed; // the highest queue + burned ever seen
    uint256 public hearings;
    uint256 public burned;
    uint256 public freed;

    constructor(BailBond[3] memory bonds, MockPons pons_, address dev_, address treasury_) {
        (b, pons, dev, treasury) = (bonds, pons_, dev_, treasury_);
        for (uint256 i; i < 3; ++i) inEth[address(b[i])] = b[i].cash();
    }

    modifier note(uint256 i) {
        _;
        BailBond x = b[i % 3];
        uint256 now_ = x.queue() + x.ethBurned() + x.dripLeft();
        require(now_ >= committed[address(x)], "committed money came back out");
        committed[address(x)] = now_;
    }

    function fees(uint256 i, uint256 v) external note(i) {
        MockCurve(b[i % 3].curve()).addFees{value: bound(v, 1, 0.3 ether)}();
    }

    function trade(uint256 i, uint256 v) external note(i) {
        MockCurve c = MockCurve(b[i % 3].curve());
        v = bound(v, 1e12, 2 ether);
        try c.buy{value: v}(v, 0, address(this)) {} catch {}
    }

    function sell(uint256 i, uint256 share) external note(i) {
        BailBond x = b[i % 3];
        MockCoin coin = MockCoin(x.coin());
        uint256 have = coin.balanceOf(address(this));
        if (have < 1e9) return;
        coin.approve(x.curve(), have);
        try MockCurve(x.curve()).sell((have * bound(share, 1, 100)) / 100, address(this)) {} catch {}
    }

    function pass(uint256 hrs) external {
        skip(bound(hrs, 1, 30) * 1 hours);
    }

    /// Straight to the next hearing, sign-in or not: without this most random stories never reach one.
    function nextDay(uint256 i, bool signs) external note(i) {
        BailBond x = b[i % 3];
        if (x.status() != Status.Bail && x.status() != Status.Warned) return;
        if (signs && x.kind() == Kind.Show) {
            vm.prank(dev);
            try x.checkIn() {} catch {}
        }
        if (block.timestamp < x.nextHearing()) vm.warp(x.nextHearing());
        _hear(x);
    }

    function hear(uint256 i) external note(i) {
        _hear(b[i % 3]);
    }

    function _hear(BailBond x) internal {
        (uint256 cut, uint256 got) = (treasury.balance, _landing(x));
        try x.hear() {
            hearings++;
            inEth[address(x)] += got;
            outEth[address(x)] += treasury.balance - cut;
            if (x.status() == Status.Burned) burned++;
            if (x.status() == Status.Free) freed++;
        } catch {}
    }

    function _landing(BailBond x) internal view returns (uint256 ready) {
        (ready,,) = x.feesWaiting();
    }

    function sweep(uint256 i) external note(i) {
        BailBond x = b[i % 3];
        inEth[address(x)] += x.sweep();
    }

    function signIn(uint256 i) external note(i) {
        vm.prank(dev);
        try b[i % 3].checkIn() {} catch {}
    }

    function topUp(uint256 i, uint256 v) external note(i) {
        BailBond x = b[i % 3];
        v = bound(v, 1, 0.2 ether);
        vm.deal(dev, v);
        vm.prank(dev);
        try x.topUp{value: v}() {
            inEth[address(x)] += v;
        } catch {}
    }

    function takeTopUp(uint256 i, uint256 v) external note(i) {
        BailBond x = b[i % 3];
        v = bound(v, 0, x.spare());
        vm.prank(dev);
        x.takeTopUp(v);
        outEth[address(x)] += v;
    }

    function claim(uint256 i) external note(i) {
        BailBond x = b[i % 3];
        uint256 v = x.owedEth();
        vm.prank(dev);
        x.claim();
        outEth[address(x)] += v;
    }

    function feed(uint256 i, uint256 v) external note(i) {
        BailBond x = b[i % 3];
        v = bound(v, 1, 1 ether);
        x.feed{value: v}();
        inEth[address(x)] += v;
    }

    function slice(uint256 i) external note(i) {
        BailBond x = b[i % 3];
        try x.burnSlice() returns (uint256 spent, uint256) {
            outEth[address(x)] += spent;
        } catch {}
    }

    function raise(uint256 i, uint128 v) external note(i) {
        BailBond x = b[i % 3];
        vm.prank(dev);
        try x.raisePromise(uint128(bound(v, 1, 0.2 ether))) {} catch {}
    }

    function renew(uint256 i, uint256 cash, uint8 kind) external note(i) {
        BailBond x = b[i % 3];
        if (x.status() != Status.Free) return;
        MockCoin coin = MockCoin(x.coin());
        if (x.owedCoins() != 0) {
            uint256 v = x.owedEth();
            vm.prank(dev);
            x.claim();
            outEth[address(x)] += v;
        }
        uint256 bag = (coin.totalSupply() * 3) / 100 + 1;
        if (coin.balanceOf(dev) < bag) return;
        cash = bound(cash, 0, 1 ether);
        Kind k = Kind(kind % 3);
        uint256 got = _landing(x); // renew() collects what came in while Free
        vm.deal(dev, cash);
        vm.startPrank(dev);
        coin.approve(address(x), bag);
        try x.renew{value: cash}(bag, Terms(k, k == Kind.Show ? 0 : 0.02 ether)) {
            inEth[address(x)] += cash + got;
        } catch {}
        vm.stopPrank();
    }

    function handBack(uint256 i, uint256 dice) external note(i) {
        BailBond x = b[i % 3];
        if (dice % 9 != 0 || x.status() != Status.Free) return;
        uint256 got = _landing(x);
        vm.prank(dev);
        x.handBack();
        inEth[address(x)] += got;
    }

    receive() external payable {}
}

contract InvariantTest is BondBase {
    Handler h;

    function setUp() public override {
        super.setUp();
        BailBond[3] memory bonds =
            [_launch(Kind.Show, 0, 500, 0.7 ether), _launch(Kind.Buyback, 0.02 ether, 1000, 0), _launch(Kind.Chest, 0.03 ether, 300, 1 ether)];
        for (uint256 i; i < 3; ++i) _quiet(bonds[i]);
        h = new Handler(bonds, pons, dev, address(treasury));
        vm.deal(address(h), 1e6 ether);
        targetContract(address(h));
    }

    /// Every wei that came in is still here or went where the rules say, and what is here covers what is owed.
    function invariant_everyWeiIsAccountedFor() public view {
        for (uint256 i; i < 3; ++i) {
            BailBond b = h.b(i);
            assertEq(h.inEth(address(b)), h.outEth(address(b)) + address(b).balance, "in = out + held");
            assertEq(address(b).balance, _money(b), "held = the sum of the pots");
        }
    }

    function invariant_everyCoinIsAccountedFor() public view {
        for (uint256 i; i < 3; ++i) {
            BailBond b = h.b(i);
            MockCoin c = MockCoin(b.coin());
            assertEq(c.balanceOf(address(b)), b.bag() + b.owedCoins(), "coins held = bag + owed");
            assertEq(c.totalSupply() + b.coinsBurned(), 1e27, "supply fell by what burned");
        }
    }

    /// The status always agrees with the list of answers.
    function invariant_statusFollowsTheAnswers() public view {
        for (uint256 i; i < 3; ++i) {
            BailBond b = h.b(i);
            Answer[] memory a = b.answers();
            uint256 kept;
            uint256 row;
            uint256 worst;
            uint256 n;
            for (uint256 k; k < a.length; ++k) {
                if (a[k].round != b.round()) continue;
                n++;
                row = a[k].kept ? 0 : row + 1;
                if (a[k].kept) kept++;
                if (row > worst) worst = row;
                assertEq(a[k].due % 1 days, 14 hours, "always 14:00 UTC");
            }
            assertEq(kept, b.kept());
            assertLe(n, 14, "a round is 14 hearings at most");
            assertLe(worst, 2);
            Status s = b.status();
            assertEq(s == Status.Burned, worst == 2, "burned means two in a row, and only that");
            if (s == Status.Warned) assertEq(row, 1);
            if (s == Status.Bail) assertEq(row, 0);
            if (s == Status.Free || s == Status.Closed) assertEq(kept, 7);
            if (s == Status.Burned) assertEq(b.bag() + b.cash() + b.chest() + b.feesIn() + b.spare(), 0);
        }
    }

    function afterInvariant() public {
        emit log_named_uint("hearings", h.hearings());
        emit log_named_uint("burned", h.burned());
        emit log_named_uint("freed", h.freed());
    }
}
