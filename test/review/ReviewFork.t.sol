// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {BailBond, Kind, NewCoin, Status, Terms} from "../../src/BailBond.sol";
import {BailoFactory} from "../../src/BailoFactory.sol";
import {
    GraduationPhase,
    ICoin,
    IPonsCurve,
    IPonsFactory,
    IPonsHook,
    LaunchedToken,
    Socials,
    TokenParams
} from "../../src/interfaces/IPons.sol";
import {PoolKey, SwapParams} from "../../src/interfaces/IV4.sol";
import {IApprove, ICurveSell, IPonsAdmin} from "../fork/Fork.t.sol";

interface IEscrow {
    function credit(address to) external payable;
    function claim() external returns (uint256);
    function balanceOf(address who) external view returns (uint256);
}

/// The launchpad's sweep operator is a contract that anybody may call. Its source is not published: these three functions
/// were found in its bytecode and tried out on the fork.
interface IOperator {
    function observe(bytes32 poolId) external returns (bool);
    function sweepPool(bytes32 poolId) external;
    function sweepCurve(address curve) external;
}

interface IPonsRescue {
    function rescueCurveFees(address token) external;
    function rescueSweptGraduation(address token, address recipient) external;
}

interface ICurveMore {
    function sellableTokens() external view returns (uint256);
    function buybackQuoteBalance() external view returns (uint256);
}

struct ModifyLiquidityParams {
    int24 tickLower;
    int24 tickUpper;
    int256 liquidityDelta;
    bytes32 salt;
}

interface IManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// Security review, December 2026, against the REAL launchpad on a fork of Robinhood Chain.
///
///   DOOR_PORT=8573 FOUNDRY_OUT=out-review FOUNDRY_CACHE_PATH=cache-review \
///     forge test --match-path 'test/review/*' --fork-url robinhood --fork-block-number 145583725 -vv
///
/// `fixed_` was a finding and keeps it shut, `held_` is an attack that never worked, `limit_` is something the contracts do not
/// promise, `fact_` something about the launchpad that a fix rests on.
contract ReviewForkTest is Test {
    address constant PONS = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant HOOK = 0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044;
    IOperator constant OPERATOR = IOperator(0xa1018c1D9655292A2dE0F7dEa9a0F848EaA8cA83);
    uint160 constant DOWN = 4295128740;
    uint160 constant UP = 1461446703485210103287273052203988822378723970341;
    uint256 constant Q96 = 1 << 96;

    BailoFactory factory;
    IEscrow escrow;
    Hand hand; // an ordinary trader on the pool
    Hand thief;
    address dev = makeAddr("dev");
    address trader = makeAddr("trader");
    address clerk = makeAddr("clerk");
    address stranger = makeAddr("stranger");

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
        escrow = IEscrow(IPonsFactory(PONS).feeEscrow());
        hand = new Hand(POOL_MANAGER);
        thief = new Hand(POOL_MANAGER);
        vm.deal(dev, 100 ether);
        vm.deal(trader, 1000 ether);
        vm.deal(address(hand), 1000 ether);
        vm.warp((block.timestamp / 1 days + 1) * 1 days + 1 hours);
    }

    // ───────────────────────────── helpers ─────────────────────────────

    function _launch(Kind kind, uint128 amount, uint256 bagBps, uint16 tax) internal returns (BailBond b) {
        NewCoin memory c;
        (c.name, c.symbol, c.description, c.taxBps) = ("A plain coin", "PLAIN", "Made on a fork, for a test.", tax);
        c.expectedEconomics = IPonsFactory(PONS).previewLaunchEconomics(0, address(0));
        vm.prank(dev);
        (, address bond) = factory.launch{value: 1 ether}(c, Terms(kind, amount), bagBps, 0);
        b = BailBond(payable(bond));
    }

    function _curveVolume(address coin, address curve, uint256 eth) internal {
        vm.startPrank(trader);
        uint256 had = ICoin(coin).balanceOf(trader);
        IPonsCurve(curve).buy{value: eth}(eth, 0, trader);
        IApprove(coin).approve(curve, type(uint256).max);
        ICurveSell(curve).sell(ICoin(coin).balanceOf(trader) - had, 0, trader);
        vm.stopPrank();
    }

    function _key(address coin) internal view returns (PoolKey memory) {
        LaunchedToken memory t = IPonsFactory(PONS).getLaunchedToken(coin);
        return PoolKey(address(0), coin, t.poolFee, t.tickSpacing, HOOK);
    }

    function _phase(address coin) internal view returns (GraduationPhase) {
        return IPonsFactory(PONS).getLaunchedToken(coin).phase;
    }

    function _sellOut(address curve) internal {
        skip(1 minutes);
        for (uint256 i; i < 14 && !IPonsCurve(curve).graduated(); ++i) {
            vm.prank(trader);
            IPonsCurve(curve).buy{value: 1 ether}(1 ether, 0, trader);
        }
        assertTrue(IPonsCurve(curve).graduated());
    }

    function _graduate(address coin, address curve) internal {
        _sellOut(curve);
        if (_phase(coin) == GraduationPhase.Swept) IPonsAdmin(PONS).createGraduatedPool(coin);
        assertEq(uint8(_phase(coin)), uint8(GraduationPhase.PoolCreated));
    }

    /// Trades that leave the whole fee in ETH: a buy of an exact number of coins, and a sale of the same coins.
    function _ethFeeVolume(PoolKey memory key, uint256 rounds) internal {
        for (uint256 i; i < rounds; ++i) {
            hand.swap(key, true, 3e25, DOWN);
            hand.swap(key, false, -3e25, UP);
        }
    }

    function _hear(BailBond b) internal returns (bool kept) {
        if (vm.getBlockTimestamp() < b.nextHearing()) vm.warp(b.nextHearing());
        vm.prank(clerk);
        kept = b.hear();
    }

    function _slot0(bytes32 id) internal view returns (uint256 sqrtP, int24 tick, uint256 liquidity) {
        bytes32 slot = keccak256(abi.encodePacked(id, bytes32(uint256(6))));
        uint256 word = uint256(IManager(POOL_MANAGER).extsload(slot));
        sqrtP = uint160(word);
        tick = int24(int256(word >> 160));
        liquidity = uint128(uint256(IManager(POOL_MANAGER).extsload(bytes32(uint256(slot) + 3))));
    }

    function _solvent(BailBond b) internal view {
        uint256 sum = b.feesIn() + b.spare() + b.cash() + b.chest() + b.dripLeft() + b.queue() + b.owedEth();
        assertEq(address(b).balance, sum, "every wei has a pot");
        assertEq(ICoin(b.coin()).balanceOf(address(b)), b.bag() + b.owedCoins(), "and every coin");
    }

    /// What the launchpad's operator needs before it converts fees that sit in the coin: observations of the price no more
    /// than five minutes apart, over at least five minutes. Anybody can make them. It also refuses a fee that is not worth
    /// one wei (GuardRefused(4)), and with it every ETH fee behind it, so a buy of a million wei goes first.
    function _strangerRunsTheOperator(PoolKey memory key) internal {
        bytes32 id = keccak256(abi.encode(key));
        for (uint256 i; i < 4; ++i) {
            vm.prank(stranger);
            OPERATOR.observe(id);
            skip(2 minutes);
        }
        hand.swap(key, true, -1e6, DOWN);
        vm.prank(stranger);
        OPERATOR.sweepPool(id);
    }

    /// A coin on its pool whose bond has promised 0.02 ETH, with nothing landed and 0.03 ETH of fees waiting in ETH.
    function _onPoolWithEthFees() internal returns (BailBond b, PoolKey memory key, bytes32 id) {
        b = _launch(Kind.Buyback, 0.02 ether, 500, 0);
        _graduate(b.coin(), b.curve());
        assertTrue(_hear(b), "the curve's fees pay the first hearing");
        key = _key(b.coin());
        id = keccak256(abi.encode(key));
        _ethFeeVolume(key, 3);
        (uint256 ready, uint256 later, uint256 inCoin) = b.feesWaiting();
        assertGt(ready, 0.02 ether, "the promise is covered");
        assertEq(later + inCoin, 0);
        assertEq(b.feesIn() + b.spare(), 0);
    }

    /// Four days without a call, on the curve, with waiting fees that cover every day several times.
    function _lateAndCovered(uint256 late) internal returns (BailBond b) {
        b = _launch(Kind.Buyback, 0.05 ether, 500, 300);
        skip(1 minutes);
        for (uint256 i; i < 4; ++i) {
            _curveVolume(b.coin(), b.curve(), 2 ether);
        }
        (uint256 ready,,) = b.feesWaiting();
        assertGt(ready, 0.5 ether);
        vm.warp(uint256(b.nextHearing()) + late);
    }

    // ───────────────────────────── the launchpad's operator ─────────────────────────────

    function test_fact_anybodyCanRunTheLaunchpadsOperator() public onlyFork {
        // On the curve, at once.
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 0);
        (address coin, address curve) = (b.coin(), b.curve());
        skip(1 minutes);
        b.sweep();
        _curveVolume(coin, curve, 1 ether);
        vm.prank(stranger);
        OPERATOR.sweepCurve(curve);
        assertGt(escrow.balanceOf(address(b)), 0.01 ether);
        // On the pool, after five minutes of price observations, which anybody can make too.
        _graduate(coin, curve);
        b.sweep();
        PoolKey memory key = _key(coin);
        hand.swap(key, true, -3 ether, DOWN);
        (uint256 ready, uint256 later, uint256 inCoin) = b.feesWaiting();
        assertEq(ready + later, 0);
        assertGt(inCoin, 0, "an ordinary buy leaves the fee in the coin");
        _strangerRunsTheOperator(key);
        uint256 got = b.sweep();
        console2.log("creator fees of a 3 ETH buy, turned into ETH by a stranger:", got);
        assertGt(got, 0.015 ether);
    }

    // ───────────────────────────── a kept promise turned into a miss ─────────────────────────────

    /// The one-wei buy no longer makes a miss: the hearing waits, the operator lands the fees, and the day is kept.
    function test_fixed_aBuyOfOneWei_theHearingWaits_andIsKeptTheSameDay() public onlyFork {
        (BailBond b, PoolKey memory key,) = _onPoolWithEthFees();
        uint256 due = b.nextHearing();
        vm.warp(due);
        vm.deal(address(thief), 1);
        thief.swap(key, true, -1, DOWN);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
        _strangerRunsTheOperator(key);
        assertLt(vm.getBlockTimestamp(), due + 10 minutes);
        assertTrue(b.hear());
        assertEq(b.strikes(), 0);
    }

    /// Ordinary buys leave their fee in the coin, and the bond cannot sell it. When it covers the promise at today's price the
    /// hearing waits for it as well. When it does not, the miss stands.
    function test_fixed_feesInTheCoin_countForThePromise() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 0);
        _graduate(b.coin(), b.curve());
        assertTrue(_hear(b), "the curve's fees pay the first hearing");
        PoolKey memory key = _key(b.coin());
        vm.warp(b.nextHearing());
        uint256 snap = vm.snapshotState();

        hand.swap(key, true, -3.5 ether, DOWN); // 0.7% of it is the creator's: 0.0245 ETH, in the coin
        (uint256 ready, uint256 later, uint256 inCoin) = b.feesWaiting();
        assertEq(ready + later, 0);
        assertGt(inCoin, 0);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
        _strangerRunsTheOperator(key);
        assertTrue(b.hear(), "landed, and kept");
        vm.revertToState(snap);

        hand.swap(key, true, -1 ether, DOWN); // 0.007 ETH: not enough whatever the operator does
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Warned));
    }

    /// Nobody lands the fees for three days: then a wallet's own call decides without them, a contract's still may not.
    function test_fixed_afterThreeDays_aWalletDecides() public onlyFork {
        (BailBond b, PoolKey memory key,) = _onPoolWithEthFees();
        vm.warp(b.nextHearing());
        vm.deal(address(thief), 1);
        thief.swap(key, true, -1, DOWN);
        skip(3 days);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
        vm.prank(stranger, stranger);
        assertFalse(b.hear());
        assertEq(uint8(b.status()), uint8(Status.Warned));
        // the next hearing is two days late, so it waits again: no two blind misses in one go
        vm.prank(stranger, stranger);
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
    }

    /// Not closed by the contract: a dev who is about to miss makes a one-wei buy, and the day's fees survive the miss. Whoever
    /// runs the operator just before the hearing prevents it, and the keeper does.
    function test_limit_aBuyOfOneWei_keepsTheDaysFeesOutOfTheFire() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        _graduate(b.coin(), b.curve());
        vm.prank(dev);
        b.checkIn();
        assertTrue(_hear(b));
        PoolKey memory key = _key(b.coin());
        _ethFeeVolume(key, 3);
        uint256 due = b.nextHearing();
        vm.warp(due);
        uint256 snap = vm.snapshotState();
        assertFalse(b.hear());
        uint256 burns = b.queue();
        assertGt(burns, 0.02 ether, "the rule: a missed day's fees burn");
        vm.revertToState(snap);

        vm.deal(address(thief), 1);
        thief.swap(key, true, -1, DOWN);
        assertFalse(b.hear());
        assertEq(b.queue(), 0, "nothing burns");
        vm.prank(dev);
        b.checkIn();
        vm.warp(due + 1 days - 10 minutes);
        _strangerRunsTheOperator(key);
        uint256 owed = b.owedEth();
        vm.warp(due + 1 days);
        assertTrue(b.hear());
        assertApproxEqRel(b.owedEth() - owed, (burns * 9) / 10, 1e15, "the next day they are the dev's, less the cut");
    }

    /// One coin-wei of fees stops only the hearings that hang on the fees behind it: not a sign-in, not a topped-up promise.
    function test_fixed_aFeeOfOneCoinWei_doesNotStopASignInOrATopUp() public onlyFork {
        BailBond s = _launch(Kind.Show, 0, 500, 0);
        _graduate(s.coin(), s.curve());
        vm.prank(dev);
        s.checkIn();
        assertTrue(_hear(s));
        PoolKey memory key = _key(s.coin());
        _ethFeeVolume(key, 3);
        _oneCoinWei(key, keccak256(abi.encode(key)));
        vm.prank(dev);
        s.checkIn();
        assertTrue(_hear(s), "signed in, and heard");

        (BailBond b, PoolKey memory k2, bytes32 id) = _onPoolWithEthFees();
        _oneCoinWei(k2, id);
        vm.prank(dev);
        b.topUp{value: 0.02 ether}();
        assertTrue(_hear(b), "topped up, and heard");
    }

    function _oneCoinWei(PoolKey memory key, bytes32 id) internal {
        (uint256 sqrtP,, uint256 liquidity) = _slot0(id);
        vm.deal(address(thief), 1000);
        thief.swap(key, true, -1000, uint160(sqrtP - (150 * Q96) / liquidity));
        assertEq(IPonsHook(HOOK).pendingFees(id, key.currency1), 1);
    }

    /// An existing coin that had the launchpad's buy-and-lock on brings an old earmark along. Switching the feature off does
    /// not clear it, and while it is there the curve keeps every later fee for the operator. The hearing waits until somebody
    /// has run it, once.
    function test_fixed_existingCoin_anOldEarmark_makesTheHearingWait() public onlyFork {
        TokenParams memory p;
        (p.name, p.symbol, p.creatorFeeRecipient, p.buybackEnabled, p.salt) =
        ("Older coin", "OLDER", dev, true, bytes32(uint256(9)));
        p.socials = Socials("", "", "", "", "");
        uint256 fee = IPonsFactory(PONS).launchFee();
        vm.startPrank(dev);
        (address coin, address curve) = IPonsFactory(PONS).launchToken{value: fee}(p, 0, address(0), new address[](0));
        IPonsCurve(curve).buy{value: 0.2 ether}(0.2 ether, 0, dev);
        uint256 bag = (ICoin(coin).totalSupply() * 4) / 100;
        IApprove(coin).approve(address(factory), bag);
        BailBond b = BailBond(payable(factory.post(coin, Terms(Kind.Buyback, 0.02 ether), bag)));
        IPonsFactory(PONS).transferCreatorFeeRecipient(coin, address(b));
        vm.stopPrank();
        b.begin();
        assertGt(ICurveMore(curve).buybackQuoteBalance(), 0, "switched off, not cleared");

        skip(1 minutes);
        for (uint256 i; i < 3; ++i) {
            _curveVolume(coin, curve, 1 ether);
        }
        (uint256 ready, uint256 later,) = b.feesWaiting();
        assertEq(ready, 0);
        assertGt(later, 0.04 ether, "twice the promise, out of reach");
        vm.warp(b.nextHearing());
        vm.expectRevert(BailBond.LaunchpadHoldsFees.selector);
        b.hear();
        vm.prank(stranger);
        OPERATOR.sweepCurve(curve);
        assertTrue(b.hear());
        assertEq(ICurveMore(curve).buybackQuoteBalance(), 0);
    }

    // ───────────────────────────── late hearings, called blind ─────────────────────────────

    /// A stranger calls four-day-old hearings from inside the launchpad's own locks: while the escrow pays them one wei, and
    /// in the middle of a sale on the curve. The bond cannot collect there, so it refuses to decide.
    function test_fixed_lateHearings_insideALock_areRefused() public onlyFork {
        BailBond b = _lateAndCovered(4 days);
        Blind s = new Blind(b, escrow);
        s.load{value: 0.05 ether}();
        vm.deal(address(s), 1);
        vm.prank(stranger, stranger);
        vm.expectRevert();
        s.viaEscrow();
        vm.prank(stranger, stranger);
        vm.expectRevert();
        s.viaSale();
        assertEq(b.answers().length, 0);
        for (uint256 i; i < 5; ++i) {
            vm.prank(stranger, stranger);
            assertTrue(b.hear(), "called normally, all five are kept");
        }
        _solvent(b);
    }

    function test_held_hearingInsideALock_isRefusedForThreeDays() public onlyFork {
        BailBond b = _lateAndCovered(3 days - 1);
        Blind s = new Blind(b, escrow);
        s.load{value: 0.05 ether}();
        vm.deal(address(s), 1);
        vm.expectRevert();
        s.viaEscrow();
        vm.expectRevert();
        s.viaSale();
        assertEq(b.answers().length, 0);
    }

    /// Starving the launchpad's calls of gas does not work: what is left for the bond is then a 64th, too little to finish.
    function test_held_lowGas_neverDecidesBlind() public onlyFork {
        BailBond b = _lateAndCovered(4 days);
        uint256 worked;
        for (uint256 gas_ = 60_000; gas_ < 700_000; gas_ += 4_000) {
            uint256 snap = vm.snapshotState();
            try b.hear{gas: gas_}() returns (bool kept) {
                assertTrue(kept, "decided blind");
                ++worked;
            } catch {}
            vm.revertToState(snap);
        }
        assertGt(worked, 10);
    }

    // ───────────────────────────── inside the pool manager ─────────────────────────────

    function test_held_insideAPoolManagerUnlock() public onlyFork {
        (BailBond b,,) = _onPoolWithEthFees();
        vm.warp(b.nextHearing());
        Inside s = new Inside(POOL_MANAGER, b);
        uint256 snap = vm.snapshotState();
        s.go(false);
        assertTrue(s.kept(), "collecting ETH fees needs no unlock, so the hearing sees them");
        vm.revertToState(snap);
        vm.expectRevert(BailBond.NoMarket.selector);
        s.go(true);
    }

    // ───────────────────────────── the launchpad's owner ─────────────────────────────

    /// `rescueCurveFees` pays the creator's share straight to the bond, past the escrow. It is a fee like any other.
    function test_fixed_rescuedCurveFees_countAsFees() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 300);
        address coin = b.coin();
        skip(1 minutes);
        _curveVolume(coin, b.curve(), 1 ether);
        address owner = IPonsAdmin(PONS).owner();
        vm.prank(owner);
        IPonsRescue(PONS).rescueCurveFees(coin);
        assertGt(b.feesIn(), 0.06 ether);
        assertTrue(_hear(b));
        _solvent(b);
    }

    /// Seven days between curve and pool without anybody seeding the pool, and the launchpad's owner may end the coin. The
    /// queue then has no market for ever. Hearings still run, and the dev still gets the bag back.
    function test_limit_rescuedCoin_queueIsStuck_hearingsRun() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 500, 0);
        address coin = b.coin();
        b.feed{value: 1 ether}();
        _sellOut(b.curve());
        assertEq(uint8(_phase(coin)), uint8(GraduationPhase.Swept));
        for (uint256 i; i < 7; ++i) {
            vm.prank(dev);
            b.checkIn();
            assertTrue(_hear(b), "hearings run between curve and pool");
        }
        skip(1 days);
        address owner = IPonsAdmin(PONS).owner();
        vm.prank(owner);
        IPonsRescue(PONS).rescueSweptGraduation(coin, owner);
        assertEq(uint8(_phase(coin)), uint8(GraduationPhase.Rescued));
        vm.expectRevert(BailBond.NoMarket.selector);
        b.burnSlice();
        vm.startPrank(dev);
        b.claim();
        b.handBack();
        vm.stopPrank();
        assertGe(ICoin(coin).balanceOf(dev), 5e25);
        assertEq(IPonsFactory(PONS).getLaunchedToken(coin).creatorFeeRecipient, dev);
        assertEq(b.queue(), 1 ether, "one ETH that nothing can move");
        _solvent(b);
    }

    // ───────────────────────────── slices ─────────────────────────────

    /// A dev who kept one week, took the stream back and brought the same coin again has two queues of committed money. The
    /// bonds of one coin share one slice, so two of them never fit into one sandwich.
    function test_fixed_twoBondsOfOneCoin_shareOneSlice() public onlyFork {
        BailBond a = _launch(Kind.Buyback, 1 ether, 500, 0);
        address coin = a.coin();
        _keepSeven(a);
        vm.startPrank(dev);
        a.claim();
        a.handBack();
        uint256 bag = ICoin(coin).balanceOf(dev);
        IApprove(coin).approve(address(factory), bag);
        BailBond b = BailBond(payable(factory.post(coin, Terms(Kind.Buyback, 1 ether), bag)));
        IPonsFactory(PONS).transferCreatorFeeRecipient(coin, address(b));
        vm.stopPrank();
        b.begin();
        _keepSeven(b);
        vm.startPrank(dev);
        b.claim();
        b.handBack();
        vm.stopPrank();
        _graduate(coin, a.curve());
        assertEq(a.queue() + b.queue(), 14 ether, "committed in two weeks");

        PoolKey memory key = _key(coin);
        bytes32 id = keccak256(abi.encode(key));
        vm.deal(address(thief), 1000 ether);
        (int256 one, uint256 alone) = _tryAround(_list(a, BailBond(payable(address(0)))), key, id, 35, false);
        assertLt(one, 0, "around one slice the fee owner loses");
        (int256 two, uint256 both) = _tryAround(_list(a, b), key, id, 35, false);
        assertLt(two, 0, "and around both bonds as well");
        assertLt(both * 100, alone * 101, "because together they spend one slice");

        // A pool slice leaves a sliver of its share unspent, and that sliver is all a second bond finds.
        (uint256 first,) = a.burnSlice();
        (uint256 rest,) = b.burnSlice();
        assertLt(rest * 100, first);
        skip(10 minutes);
        (uint256 next,) = b.burnSlice();
        assertGt(next * 100, first * 99, "ten minutes later it is the other one's turn");
    }

    function _keepSeven(BailBond b) internal {
        for (uint256 i; i < 7; ++i) {
            vm.prank(dev);
            b.topUp{value: 1 ether}();
            assertTrue(_hear(b));
        }
        assertEq(uint8(b.status()), uint8(Status.Free));
    }

    /// One slice, at every size of pump from 2% to nine times the price, with and without a wall of the trader's own coins
    /// laid right above the price for the slice to run into (a range position pays no fee to the launchpad). The trader is
    /// credited with the whole creator fee of both legs. They always lose.
    function test_held_oneSlice_isNotWorthASandwich_evenWithOwnLiquidity() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 300, 0);
        b.feed{value: 5 ether}();
        _graduate(b.coin(), b.curve());
        PoolKey memory key = _key(b.coin());
        bytes32 id = keccak256(abi.encode(key));
        vm.deal(address(thief), 1000 ether);
        uint256[7] memory steps = [uint256(1), 2, 5, 15, 35, 70, 110];
        for (uint256 i; i < 7; ++i) {
            for (uint256 wall; wall < 2; ++wall) {
                (int256 won, uint256 spent) =
                    _tryAround(_list(b, BailBond(payable(address(0)))), key, id, steps[i], wall == 1);
                console2.log(
                    string.concat(
                        "pumped by ",
                        vm.toString(steps[i] * 200),
                        " ticks, ",
                        wall == 1 ? "own wall, " : "plain, ",
                        "slice ",
                        vm.toString(spent),
                        ", won:"
                    ),
                    won
                );
                assertLt(won, 0);
            }
        }
    }

    function _list(BailBond a, BailBond b) internal pure returns (BailBond[] memory l) {
        l = new BailBond[](address(b) == address(0) ? 1 : 2);
        l[0] = a;
        if (l.length == 2) l[1] = b;
    }

    /// Runs one round trip and rolls it back. Positive: the trader, who is also paid the creator fees, comes out ahead.
    function _tryAround(BailBond[] memory bonds, PoolKey memory key, bytes32 id, uint256 steps, bool wall)
        internal
        returns (int256 won, uint256 spent)
    {
        uint256 snap = vm.snapshotState();
        (uint256 sqrtP, int24 tick, uint256 liquidity) = _slot0(id);
        int24 target = (tick / 200) * 200 - int24(int256(steps * 200)) + 200;
        uint256 sqrtT = Ticks.at(target);
        uint256 coins = (liquidity * (sqrtP - sqrtT)) / Q96;
        uint256 had = address(thief).balance;
        uint256 fees = IPonsHook(HOOK).pendingFees(id, address(0));
        thief.swap(key, true, int256(coins), DOWN);
        int256 brick;
        if (wall) {
            brick = int256((((coins * Q96) / (sqrtT - Ticks.at(target - 200))) * 999) / 1000);
            thief.range(key, target - 200, target, brick);
        }
        for (uint256 i; i < bonds.length; ++i) {
            (uint256 s,) = bonds[i].burnSlice();
            spent += s;
        }
        if (wall) thief.range(key, target - 200, target, -brick);
        thief.swap(key, false, -int256(ICoin(key.currency1).balanceOf(address(thief))), UP);
        won = int256(address(thief).balance) - int256(had);
        won += int256(((IPonsHook(HOOK).pendingFees(id, address(0)) - fees) * 7000) / 10_000);
        // The slices' own creator fee would have come in without the trader.
        won -= int256((spent * 70) / 10_100);
        vm.revertToState(snap);
    }

    /// The slice that buys the last coins of a curve ends the curve. Nothing gets lost on the way.
    function test_held_theSliceThatFinishesTheCurve() public onlyFork {
        BailBond b = _launch(Kind.Buyback, 0.02 ether, 500, 100);
        address coin = b.coin();
        address curve = b.curve();
        b.feed{value: 3 ether}();
        skip(1 minutes);
        (uint256 q, uint256 t) = IPonsCurve(curve).getReserves();
        uint256 want = ICurveMore(curve).sellableTokens() - 1e23;
        uint256 pay = (((q * want) / (t - want)) * 10_000) / 9_800;
        vm.prank(trader);
        IPonsCurve(curve).buy{value: pay}(pay, 0, trader);
        assertFalse(IPonsCurve(curve).graduated());
        assertLt(ICurveMore(curve).sellableTokens(), 1.1e23);
        (uint256 spent, uint256 coins) = b.burnSlice();
        console2.log("the last slice spent and burned:", spent, coins);
        assertTrue(IPonsCurve(curve).graduated());
        _solvent(b);
        assertGt(b.sweep(), 0, "the curve's last fees are at the escrow");
        _solvent(b);
        assertTrue(_hear(b));
        IPonsAdmin(PONS).createGraduatedPool(coin);
        skip(10 minutes);
        (spent,) = b.burnSlice();
        assertGt(spent, 0);
        _solvent(b);
    }

    /// The retry loop halves a slice when the pool refuses it. Little gas cannot be used to make slices smaller.
    function test_held_lowGas_neverShrinksASlice() public onlyFork {
        BailBond b = _launch(Kind.Show, 0, 300, 0);
        b.feed{value: 5 ether}();
        _graduate(b.coin(), b.curve());
        uint256 snap = vm.snapshotState();
        (uint256 full,) = b.burnSlice();
        vm.revertToState(snap);
        uint256 worked;
        for (uint256 gas_ = 100_000; gas_ < 900_000; gas_ += 5_000) {
            snap = vm.snapshotState();
            try b.burnSlice{gas: gas_}() returns (uint256 spent, uint256) {
                assertEq(spent, full);
                ++worked;
            } catch {}
            vm.revertToState(snap);
        }
        assertGt(worked, 10);
    }

    // ───────────────────────────── terms ─────────────────────────────

    /// "The coin's own creator tax (0 to 3%)" holds for coins that already trade, too.
    function test_fixed_existingCoin_withATenPercentTax_isRefused() public onlyFork {
        TokenParams memory p;
        (p.name, p.symbol, p.creatorFeeRecipient, p.creatorTaxBps, p.salt) =
        ("Older coin", "OLDER", dev, 1000, bytes32(uint256(10)));
        p.socials = Socials("", "", "", "", "");
        uint256 fee = IPonsFactory(PONS).launchFee();
        vm.startPrank(dev);
        (address coin, address curve) = IPonsFactory(PONS).launchToken{value: fee}(p, 0, address(0), new address[](0));
        IPonsCurve(curve).buy{value: 0.2 ether}(0.2 ether, 0, dev);
        uint256 bag = (ICoin(coin).totalSupply() * 4) / 100;
        IApprove(coin).approve(address(factory), bag);
        vm.expectRevert(BailBond.BadTax.selector);
        factory.post(coin, Terms(Kind.Show, 0), bag);
        vm.stopPrank();
    }
}

/// A trader with every kind of order: exact input, exact output, any price limit, and range positions.
contract Hand {
    IManager immutable pm;

    constructor(address pm_) {
        pm = IManager(pm_);
    }

    receive() external payable {}

    function swap(PoolKey memory key, bool buying, int256 amount, uint160 limit)
        external
        returns (int128 eth, int128 coin)
    {
        return abi.decode(pm.unlock(abi.encode(true, key, buying, amount, limit, int24(0), int24(0))), (int128, int128));
    }

    function range(PoolKey memory key, int24 lower, int24 upper, int256 liquidity)
        external
        returns (int128 eth, int128 coin)
    {
        return abi.decode(
            pm.unlock(abi.encode(false, key, false, liquidity, uint160(0), lower, upper)), (int128, int128)
        );
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm));
        (bool trade, PoolKey memory key, bool buying, int256 amount, uint160 limit, int24 lower, int24 upper) =
            abi.decode(data, (bool, PoolKey, bool, int256, uint160, int24, int24));
        int256 delta;
        if (trade) delta = pm.swap(key, SwapParams(buying, amount, limit), "");
        else (delta,) = pm.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, amount, 0), "");
        (int128 e, int128 c) = (int128(delta >> 128), int128(delta));
        if (e < 0) {
            pm.sync(address(0));
            pm.settle{value: uint256(uint128(-e))}();
        } else if (e > 0) {
            pm.take(address(0), address(this), uint256(uint128(e)));
        }
        if (c < 0) {
            pm.sync(key.currency1);
            ICoin(key.currency1).transfer(address(pm), uint256(uint128(-c)));
            pm.settle();
        } else if (c > 0) {
            pm.take(key.currency1, address(this), uint256(uint128(c)));
        }
        return abi.encode(e, c);
    }
}

/// Calls two hearings while a lock of the launchpad is on.
contract Blind {
    BailBond immutable b;
    IEscrow immutable e;
    bool armed;

    constructor(BailBond b_, IEscrow e_) {
        (b, e) = (b_, e_);
    }

    function load() external payable {
        IPonsCurve(b.curve()).buy{value: msg.value}(msg.value, 0, address(this));
        IApprove(b.coin()).approve(b.curve(), type(uint256).max);
    }

    function viaEscrow() external {
        e.credit{value: 1}(address(this));
        armed = true;
        e.claim();
    }

    function viaSale() external {
        uint256 coins = ICoin(b.coin()).balanceOf(address(this));
        address curve = b.curve();
        armed = true;
        ICurveSell(curve).sell(coins, 0, address(this));
    }

    receive() external payable {
        if (!armed) return;
        armed = false;
        b.hear();
        b.hear();
    }
}

/// Calls the bond from inside a pool manager unlock of its own.
contract Inside {
    IManager immutable pm;
    BailBond immutable b;
    bool public kept;

    constructor(address pm_, BailBond b_) {
        (pm, b) = (IManager(pm_), b_);
    }

    function go(bool slice) external {
        pm.unlock(abi.encode(slice));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (abi.decode(data, (bool))) b.burnSlice();
        else kept = b.hear();
        return "";
    }
}

/// v4-core's TickMath.getSqrtPriceAtTick.
library Ticks {
    function at(int24 tick) internal pure returns (uint256) {
        uint256 a = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
        uint256 p = a & 1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
        if (a & 0x2 != 0) p = (p * 0xfff97272373d413259a46990580e213a) >> 128;
        if (a & 0x4 != 0) p = (p * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (a & 0x8 != 0) p = (p * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (a & 0x10 != 0) p = (p * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (a & 0x20 != 0) p = (p * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (a & 0x40 != 0) p = (p * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (a & 0x80 != 0) p = (p * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (a & 0x100 != 0) p = (p * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (a & 0x200 != 0) p = (p * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (a & 0x400 != 0) p = (p * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (a & 0x800 != 0) p = (p * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (a & 0x1000 != 0) p = (p * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (a & 0x2000 != 0) p = (p * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (a & 0x4000 != 0) p = (p * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (a & 0x8000 != 0) p = (p * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (a & 0x10000 != 0) p = (p * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (a & 0x20000 != 0) p = (p * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (a & 0x40000 != 0) p = (p * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (a & 0x80000 != 0) p = (p * 0x48a170391f7dc42444e8fa2) >> 128;
        if (tick > 0) p = type(uint256).max / p;
        return (p >> 32) + (p % (1 << 32) == 0 ? 0 : 1);
    }
}
