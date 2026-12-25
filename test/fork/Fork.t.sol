// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {BailBond, Kind, NewCoin, Status, Terms} from "../../src/BailBond.sol";
import {BailoFactory} from "../../src/BailoFactory.sol";
import {BailoLens, Look} from "../../src/BailoLens.sol";
import {
    GraduationPhase, ICoin, IPonsCurve, IPonsFactory, IPonsHook, LaunchedToken, Socials, TokenParams
} from "../../src/interfaces/IPons.sol";
import {PoolKey} from "../../src/interfaces/IV4.sol";
import {PoolTrader} from "../../script/PoolTrader.sol";

interface IPonsAdmin {
    function owner() external view returns (address);
    function setCreatorFeeRecipient(address token, address to) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function createGraduatedPool(address token) external returns (uint256);
}

interface ICurveSell {
    function sell(uint256 tokensIn, uint256 minQuoteOut, address recipient) external returns (uint256);
}

interface IApprove {
    function approve(address, uint256) external returns (bool);
}

interface IHookAdmin {
    function feeSweepOperator() external view returns (address);
}

/// The ten proofs, against the REAL contracts of the launchpad on a fork of Robinhood Chain:
///
///   forge test --match-path 'test/fork/*' --fork-url robinhood --fork-block-number 145583725 -vv
///
/// Its factory, curves, escrow, coins, v4 pool manager, hook and locker are the deployed ones. Off a fork every test here
/// skips itself. (Proof 2, how often the launchpad's operator collects, is a measurement and not a test.)
contract ForkTest is Test {
    address constant PONS = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044;

    BailoFactory factory;
    BailoLens lens;
    PoolTrader pool;
    address dev = makeAddr("dev");
    address trader = makeAddr("trader");
    address clerk = makeAddr("clerk");

    modifier onlyFork() {
        if (block.chainid != 4663) {
            vm.skip(true);
            return;
        }
        _;
    }

    function setUp() public {
        if (block.chainid != 4663) return;
        factory = new BailoFactory(PONS, POOL_MANAGER, HOOK, makeAddr("operations"));
        lens = new BailoLens(address(factory));
        pool = new PoolTrader(POOL_MANAGER);
        vm.deal(dev, 100 ether);
        vm.deal(trader, 1000 ether);
        // Every story starts at 01:00 UTC, so that its first hearing is the same day.
        vm.warp((block.timestamp / 1 days + 1) * 1 days + 1 hours);
    }

    // ───────────────────────────── helpers ─────────────────────────────

    function _new(string memory symbol, uint16 tax) internal view returns (NewCoin memory c) {
        (c.name, c.symbol, c.description, c.taxBps) = ("A plain coin", symbol, "Made on a fork, for a test.", tax);
        c.expectedEconomics = IPonsFactory(PONS).previewLaunchEconomics(0, address(0));
    }

    function _launch(Kind kind, uint128 amount, uint256 bagBps, uint16 tax) internal returns (BailBond b) {
        NewCoin memory c = _new("PLAIN", tax);
        vm.prank(dev);
        (, address bond) = factory.launch{value: 1 ether}(c, Terms(kind, amount), bagBps, 0);
        b = BailBond(payable(bond));
    }

    /// Volume with the price left where it was: buys and sells the same coins again.
    function _volume(BailBond b, uint256 eth) internal {
        address coin = b.coin();
        address curve = b.curve();
        vm.startPrank(trader);
        if (IPonsFactory(PONS).getLaunchedToken(coin).phase == GraduationPhase.NotGraduated) {
            uint256 had = ICoin(coin).balanceOf(trader);
            IPonsCurve(curve).buy{value: eth}(eth, 0, trader);
            IApprove(coin).approve(curve, type(uint256).max);
            ICurveSell(curve).sell(ICoin(coin).balanceOf(trader) - had, 0, trader);
        } else {
            uint256 had = ICoin(coin).balanceOf(trader);
            pool.buy{value: eth}(_key(coin));
            IApprove(coin).approve(address(pool), type(uint256).max);
            pool.sell(_key(coin), ICoin(coin).balanceOf(trader) - had);
        }
        vm.stopPrank();
    }

    function _key(address coin) internal view returns (PoolKey memory) {
        LaunchedToken memory t = IPonsFactory(PONS).getLaunchedToken(coin);
        return PoolKey(address(0), coin, t.poolFee, t.tickSpacing, HOOK);
    }

    function _operatorCollects(address coin) internal {
        // A prank is spent by the next outside call, so everything is read first.
        bytes32 id = keccak256(abi.encode(_key(coin)));
        address operator = IHookAdmin(HOOK).feeSweepOperator();
        vm.prank(operator);
        IPonsHook(HOOK).sweepPoolFees(id, 1, 0);
    }

    function _graduate(BailBond b) internal {
        address coin = b.coin();
        address curve = b.curve();
        skip(1 minutes); // the first seconds of a coin carry a snipe tax for everyone but the bond
        for (uint256 i; i < 14 && !IPonsCurve(curve).graduated(); ++i) {
            vm.prank(trader);
            IPonsCurve(curve).buy{value: 1 ether}(1 ether, 0, trader);
        }
        assertTrue(IPonsCurve(curve).graduated(), "the curve sold out");
        if (IPonsFactory(PONS).getLaunchedToken(coin).phase == GraduationPhase.Swept) {
            // Between its curve and its pool a coin trades nowhere, so the queue waits.
            b.feed{value: 1 ether}();
            skip(11 minutes);
            vm.expectRevert(BailBond.NoMarket.selector);
            b.burnSlice();
            IPonsAdmin(PONS).createGraduatedPool(coin);
        }
        assertEq(uint8(IPonsFactory(PONS).getLaunchedToken(coin).phase), uint8(GraduationPhase.PoolCreated));
    }

    function _hear(BailBond b) internal returns (bool kept) {
        if (block.timestamp < b.nextHearing()) vm.warp(b.nextHearing());
        vm.prank(clerk);
        kept = b.hear();
    }

    function _solvent(BailBond b) internal view {
        uint256 sum = b.feesIn() + b.spare() + b.cash() + b.chest() + b.dripLeft() + b.queue() + b.owedEth();
        assertEq(address(b).balance, sum, "every wei has a pot");
        assertEq(ICoin(b.coin()).balanceOf(address(b)), b.bag() + b.owedCoins(), "and every coin");
    }

    // ───────────────────────────── the proofs ─────────────────────────────

    function test_01_launchBagAndBond_inOneTransaction() public onlyFork {
        uint256 before = dev.balance;
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        address coin = b.coin();
        LaunchedToken memory t = IPonsFactory(PONS).getLaunchedToken(coin);
        assertEq(t.deployer, address(b), "the bond is the launcher");
        assertEq(t.creatorFeeRecipient, address(b), "and gets the fees");
        assertEq(ICoin(coin).balanceOf(dev), 0, "the dev holds nothing");
        assertGe(b.bag(), 5e25);
        assertLt(b.bag(), 5e25 + 1e12);
        console2.log("a 5% bag, launch fee included, in wei:", before - dev.balance);
        assertApproxEqAbs(before - dev.balance, 0.0898146 ether, 1e13, "$137.42 with ETH at $1,530");
        vm.startPrank(dev);
        vm.expectRevert(BailBond.WrongStatus.selector);
        b.handBack();
        vm.expectRevert();
        IPonsFactory(PONS).transferCreatorFeeRecipient(coin, dev);
        b.claim();
        vm.stopPrank();
        assertEq(ICoin(coin).balanceOf(dev), 0, "and cannot get at the bag");
        _solvent(b);
    }

    function test_03_fullWeek_throughGraduation() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 100);
        ICoin c = ICoin(b.coin());
        skip(1 minutes);
        for (uint256 i; i < 3; ++i) {
            _volume(b, 1 ether);
            assertTrue(_hear(b), "kept on the curve");
            _solvent(b);
        }
        _graduate(b);
        for (uint256 i; i < 4; ++i) {
            _volume(b, 1.2 ether);
            if (i % 2 == 0) _operatorCollects(address(c));
            else {
                // Nobody collected today: the dev covers the gap.
                vm.prank(dev);
                b.topUp{value: 0.02 ether}();
            }
            skip(11 minutes);
            uint256 supply = c.totalSupply();
            (uint256 spent, uint256 coins) = b.burnSlice();
            assertGt(spent, 0);
            assertEq(supply - c.totalSupply(), coins, "bought on the pool and burned");
            assertTrue(_hear(b), "kept in the pool");
            _solvent(b);
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
        vm.startPrank(dev);
        b.claim();
        assertGe(c.balanceOf(dev), 5e25, "the whole bag came back");
        b.handBack();
        vm.stopPrank();
        assertEq(IPonsFactory(PONS).getLaunchedToken(address(c)).creatorFeeRecipient, dev, "and the fee stream");
        assertGt(address(factory.treasury()).balance, 0);
        _solvent(b);
    }

    function test_04_twoMisses_supplyFallsByTheBagThatWasLeft() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        ICoin c = ICoin(b.coin());
        skip(1 minutes);
        for (uint256 i; i < 2; ++i) {
            vm.prank(dev);
            b.checkIn();
            assertTrue(_hear(b));
        }
        assertFalse(_hear(b));
        assertEq(uint8(b.status()), uint8(Status.Warned));
        uint256 left = b.bag();
        uint256 supply = c.totalSupply();
        assertFalse(_hear(b));
        assertEq(uint8(b.status()), uint8(Status.Burned));
        assertEq(supply - c.totalSupply(), left);
        console2.log("burned, in whole coins:", left / 1e18);
        // Every later fee burns.
        _volume(b, 1 ether);
        uint256 q = b.queue();
        assertGt(b.sweep(), 0);
        assertGt(b.queue(), q);
        _solvent(b);
    }

    function test_05_missKeep_fourteenHearings_neverBurned() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 300, 0);
        for (uint256 i; i < 14; ++i) {
            if (i % 2 == 1) {
                vm.prank(dev);
                b.checkIn();
            }
            assertEq(_hear(b), i % 2 == 1);
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
        _solvent(b);
    }

    function test_06_existingCoin_joinsGoesFreeAndGetsItsStreamBack() public onlyFork {
        // A coin the dev launched on the launchpad alone, with the launchpad's buy-and-lock switched on.
        TokenParams memory p;
        (p.name, p.symbol, p.creatorFeeRecipient, p.buybackEnabled, p.salt) = ("Older coin", "OLDER", dev, true, bytes32(uint256(7)));
        p.socials = Socials("", "", "", "", "");
        uint256 fee = IPonsFactory(PONS).launchFee();
        vm.startPrank(dev);
        (address coin, address curve) = IPonsFactory(PONS).launchToken{value: fee}(p, 0, address(0), new address[](0));
        IPonsCurve(curve).buy{value: 0.2 ether}(0.2 ether, 0, dev);
        skip(3 days);
        uint256 bag = (ICoin(coin).totalSupply() * 4) / 100;
        IApprove(coin).approve(address(factory), bag);
        BailBond b = BailBond(payable(factory.post(coin, Terms(Kind.Show, 0), bag)));
        IPonsFactory(PONS).transferCreatorFeeRecipient(coin, address(b));
        vm.stopPrank();
        b.begin();
        assertFalse(IPonsFactory(PONS).getLaunchedToken(coin).buybackEnabled);
        assertEq(b.bag(), bag);
        for (uint256 i; i < 7; ++i) {
            _volume(b, 0.5 ether);
            vm.prank(dev);
            b.checkIn();
            assertTrue(_hear(b));
        }
        vm.startPrank(dev);
        b.handBack();
        b.claim();
        vm.stopPrank();
        assertEq(IPonsFactory(PONS).getLaunchedToken(coin).creatorFeeRecipient, dev);
        assertGe(ICoin(coin).balanceOf(dev), bag);
        _solvent(b);
    }

    function test_07_ownerRedirect_leavesTheBagOnBail() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        address coin = b.coin();
        address elsewhere = makeAddr("elsewhere");
        address owner = IPonsAdmin(PONS).owner();
        vm.prank(owner);
        IPonsAdmin(PONS).setCreatorFeeRecipient(coin, elsewhere);
        Look memory v = lens.look(address(b));
        assertEq(v.redirectTo, elsewhere, "the notice is readable");
        assertEq(v.redirectAt, block.timestamp + 3 days);
        for (uint256 i; i < 3; ++i) {
            vm.prank(dev);
            b.checkIn();
            assertTrue(_hear(b));
        }
        skip(1 days);
        IPonsAdmin(PONS).executeCreatorFeeRecipientChange(coin);
        _volume(b, 1 ether);
        assertEq(b.sweep(), 0, "future fees are gone");
        assertGt(b.bag(), 0, "the bag is still here");
        assertFalse(_hear(b), "and hearings go on");
        _solvent(b);
    }

    function test_08_topUp_coversAHearingWithNoFees() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 300, 0);
        vm.prank(dev);
        b.topUp{value: 0.05 ether}();
        assertTrue(_hear(b));
        assertFalse(_hear(b), "the next day there is nothing left to pay with");
        assertEq(uint8(b.status()), uint8(Status.Warned));
    }

    /// A trader who buys right before a slice and sells right behind it, at several sizes, on the curve and on the pool.
    function test_09_tradingAroundASlice_losesMoney() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.05 ether, 500, 0);
        b.feed{value: 5 ether}();
        skip(1 minutes);
        vm.prank(trader);
        IPonsCurve(b.curve()).buy{value: 1 ether}(1 ether, 0, trader);
        uint256[4] memory sizes = [uint256(0.01 ether), 0.1 ether, 0.6 ether, 1.5 ether];
        for (uint256 i; i < 4; ++i) {
            skip(11 minutes);
            _aroundASlice(b, sizes[i], "curve");
        }
        _graduate(b);
        for (uint256 i; i < 4; ++i) {
            skip(11 minutes);
            _aroundASlice(b, sizes[i] * 3, "pool");
        }
    }

    /// Two traders are checked. A stranger loses both fees. The worst case is a dev who is Free and still gets the whole
    /// creator fee back, on both legs, once the launchpad has handed it over: the launchpad's own 0.3% is what beats them.
    function _aroundASlice(BailBond b, uint256 size, string memory where) internal {
        address coin = b.coin();
        address curve = b.curve();
        address thief = makeAddr("thief");
        bool onPool = IPonsFactory(PONS).getLaunchedToken(coin).phase == GraduationPhase.PoolCreated;
        PoolKey memory key = _key(coin);
        if (onPool) _operatorCollects(coin);
        b.sweep();
        vm.deal(thief, size);
        vm.startPrank(thief);
        if (onPool) pool.buy{value: size}(key);
        else IPonsCurve(curve).buy{value: size}(size, 0, thief);
        (uint256 spent,) = b.burnSlice();
        uint256 coins = ICoin(coin).balanceOf(thief);
        IApprove(coin).approve(onPool ? address(pool) : curve, coins);
        if (onPool) pool.sell(key, coins);
        else ICurveSell(curve).sell(coins, 0, thief);
        vm.stopPrank();
        if (onPool) _operatorCollects(coin);
        // The slice pays the trading fee too. That part would have come in without the thief.
        uint256 paidBack = b.sweep() - (spent * 69) / 10_000;
        uint256 stranger = size - thief.balance; // reverts if a stranger came out ahead
        uint256 owner = size - thief.balance - paidBack; // reverts if even the fee owner came out ahead
        console2.log(where, size, stranger, owner);
        assertGt(stranger, (size * 60) / 10_000 / 2);
        assertGt(owner, 0);
    }

    function test_10_twoBonds_notOneWeiCrosses() public onlyFork {
        BailBond a = _launch(Kind.Show, 0, 300, 300);
        BailBond b = _launch(Kind.Show, 0, 300, 0);
        skip(1 minutes);
        a.sweep();
        b.sweep();
        (uint256 fa, uint256 fb) = (a.feesIn(), b.feesIn());
        _volume(a, 1 ether);
        assertEq(b.sweep(), 0);
        uint256 got = a.sweep();
        assertGt(got, 0.07 ether, "3.7% of two ETH of trades");
        assertEq(a.feesIn(), fa + got);
        assertEq(b.feesIn(), fb);
        _solvent(a);
        _solvent(b);
    }

    // ───────────────────────────── cheating, against the real locks ─────────────────────────────

    function test_hearingInsideARealSale_isRefused() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 0);
        skip(1 minutes);
        Spoiler s = new Spoiler(b);
        vm.deal(address(s), 1 ether);
        s.load();
        _volume(b, 2 ether);
        vm.warp(b.nextHearing());
        s.strike();
        assertTrue(s.tried());
        assertFalse(s.worked(), "refused while the curve is locked");
        assertTrue(_hear(b), "and kept when it is called normally");
    }

    /// Exact-output buys leave the fee in ETH, so with nothing waiting in the coin the bond collects from the pool by itself.
    function test_poolFeesInEth_theBondCollectsAlone() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 500, 100);
        address coin = b.coin();
        _graduate(b);
        b.sweep();
        PoolKey memory key = _key(coin);
        vm.prank(trader);
        pool.buyExactly{value: 2 ether}(key, 1e24);
        (uint256 ready,, uint256 inCoin) = b.feesWaiting();
        assertGt(ready, 0);
        assertEq(inCoin, 0);
        assertApproxEqAbs(b.sweep(), ready, 1, "the forecast is right to the wei the launchpad rounds");
        // One ordinary buy, and collecting is the operator's again.
        vm.prank(trader);
        pool.buy{value: 0.1 ether}(key);
        (ready,, inCoin) = b.feesWaiting();
        assertEq(ready, 0);
        assertGt(inCoin, 0);
        assertEq(b.sweep(), 0);
        _operatorCollects(coin);
        assertGt(b.sweep(), 0);
    }
}

contract Spoiler {
    BailBond b;
    bool public tried;
    bool public worked;

    constructor(BailBond b_) {
        b = b_;
    }

    function load() external {
        IPonsCurve(b.curve()).buy{value: 0.1 ether}(0.1 ether, 0, address(this));
        IApprove(b.coin()).approve(b.curve(), type(uint256).max);
    }

    function strike() external {
        ICurveSell(b.curve()).sell(ICoin(b.coin()).balanceOf(address(this)), 0, address(this));
    }

    receive() external payable {
        tried = true;
        try b.hear() {
            worked = true;
        } catch {}
    }
}
