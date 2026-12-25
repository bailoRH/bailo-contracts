// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Burner} from "./Burner.sol";
import {Guard} from "./lib/Guard.sol";
import {Math} from "./lib/Math.sol";
import {
    IPonsCurve,
    IPonsHook,
    ICoin,
    LaunchedToken,
    TokenParams,
    Socials,
    GraduationPhase
} from "./interfaces/IPons.sol";

/// The three promises a dev can make. One bond, one promise.
enum Kind {
    Show, // sign in from the dev wallet once between two hearings
    Buyback, // at least `amount` into the burn queue at every hearing
    Chest // at least `amount` into a locked chest at every hearing
}

enum Status {
    None,
    Opening, // an existing coin: the bag is in, the fees are not routed here yet
    Bail,
    Warned, // one miss, the next hearing decides
    Burned, // two misses in a row, final
    Free, // seven kept hearings
    Closed // the fee stream went back to the dev
}

struct Terms {
    Kind kind;
    uint128 amount; // wei promised at every hearing, zero for Show
}

struct NewCoin {
    string name;
    string symbol;
    string logo;
    string description;
    string x;
    string website;
    uint16 taxBps;
    bytes32 expectedEconomics;
}

/// One hearing, as it was decided. Kept on chain, so the record needs no server.
struct Answer {
    uint40 due; // the 14:00 UTC it was for
    uint40 at; // when it was called
    uint16 round;
    bool kept;
    uint96 fees; // creator fees it judged
    uint96 promised; // what the promise moved to the burn queue or the chest
    uint96 toDev;
    address clerk; // who called it
}

struct Slice {
    uint40 at;
    uint96 spent;
    uint112 coins;
}

interface IBailoSeat {
    function seat(address coin) external;
    function usedShare(address coin) external view returns (uint256);
    function noteShare(address coin, uint256 share) external;
}

/// @title  BailBond
/// @notice Holds the bail of ONE coin: a bag of the coin, its creator fees and optional cash. The coin's dev makes one
///         public promise. Every day at 14:00 UTC anyone can call the hearing, and this contract checks the promise.
///
///           kept                   a seventh of bag and cash goes back to the dev, with the day's fees
///           missed                 the day's fees join the burn queue
///           missed twice in a row  the rest of the bag burns, and so does every later fee
///           kept seven times       the dev is free
///
///         There is no owner, no pause and no upgrade, and no address can change the dev, the promise downwards or the
///         cut. Every coin has its own copy of this contract, because the launchpad's escrow keeps one balance per
///         recipient: one copy per coin is what keeps two coins' fees apart.
contract BailBond is Burner, Guard {
    uint256 public constant HEARINGS = 7;
    /// 14:00 UTC, one hour for every coin.
    uint256 public constant HOUR = 14 hours;
    /// The first hearing is the first 14:00 UTC at least this long after the bond opens.
    uint256 public constant NOTICE = 12 hours;
    /// Bailo's part of the fees a kept hearing releases. Nothing on a miss, nothing on a bag.
    uint256 public constant CUT_BPS = 1000;
    uint256 public constant MIN_BAG_BPS = 300;
    uint256 public constant MAX_BAG_BPS = 1000;
    uint256 public constant MAX_TAX_BPS = 300;
    uint256 public constant MIN_PROMISE = 0.01 ether;
    /// Version 1 has a ceiling on cash, so a bug has one too.
    uint256 public constant MAX_CASH = 1 ether;
    uint256 public constant SLICE_GAP = 10 minutes;
    /// A chest that ends free leaves in this many equal daily parts, each one bought back and burned.
    uint256 public constant CHEST_PARTS = 30;
    /// How long a hearing waits for a launchpad that refuses to hand over fees it holds for this bond. See `hear`.
    uint256 public constant PATIENCE = 3 days;

    address public immutable factory;
    address public immutable treasury;

    address public coin;
    address public dev;
    /// The coin's curve. It may send ETH here: what a buy at its very end could not use.
    address public curve;

    Status public status;
    Kind public kind;
    uint8 public kept;
    uint8 public strikes;
    uint16 public round;
    uint40 public nextHearing;
    uint40 public openedAt;
    uint40 public lastSlice;
    /// Wei promised at every hearing. Zero for Show.
    uint128 public amount;

    /// The bail.
    uint256 public bag; // coins still held
    uint256 public bagAtStart;
    uint256 public cash;
    uint256 public chest;
    /// Creator fees that landed since the last hearing.
    uint256 public feesIn;
    /// The dev's own money, there to cover a promise on a slow day. Theirs until a hearing uses it.
    uint256 public spare;
    /// Committed money. It can only buy the coin and burn it.
    uint256 public queue;
    /// Released to the dev and not collected yet.
    uint256 public owedEth;
    uint256 public owedCoins;
    /// The chest of a round that ended free, on its way into the burn queue.
    uint256 public dripLeft;
    uint8 public dripParts;
    uint40 public dripAt;

    uint256 public coinsBurned;
    uint256 public ethBurned;

    /// Show up: hearing time => the dev signed in for it.
    mapping(uint256 hearing => bool) public checkedIn;
    Answer[] internal _answers;
    Slice[] internal _slices;

    event Opened(uint16 indexed round, Kind kind, uint256 amount, uint256 bag, uint256 cash, uint256 firstHearing);
    event CheckedIn(uint256 indexed hearing);
    event SpareChanged(uint256 spare);
    event PromiseRaised(uint256 amount);
    event FeesLanded(uint256 amount);
    event Heard(uint16 indexed round, uint256 indexed due, bool indexed kept, uint256 fees, uint256 promised, uint256 toDev, uint256 toBailo, uint256 coinsBack, address clerk);
    event BagBurned(uint256 coins, uint256 toQueue);
    event Freed(uint16 indexed round);
    event Fed(address indexed from, uint256 amount);
    event SliceBurned(uint256 spent, uint256 coins);
    event Claimed(uint256 eth, uint256 coins);
    event ClosedBy(address dev);

    error OnlyFactory();
    error OnlyDev();
    error AlreadyOpen();
    error NotOnBail();
    error WrongStatus();
    error WrongPromise();
    error AlreadyCheckedIn();
    error TooEarly();
    error TooSoon();
    error BadPromise();
    error BadBag();
    error BadTax();
    error TooMuchCash();
    error NotEnoughEth();
    error FeesNotRouted();
    error RedirectWaiting();
    error NoMarket();
    error NothingToBurn();
    error LaunchpadHoldsFees();
    error TransferFailed();
    error Unexpected();

    modifier onlyDev() {
        if (msg.sender != dev) revert OnlyDev();
        _;
    }

    /// @param treasury_ where the cut goes. The factory deploys both, so neither can be swapped later.
    constructor(address pons_, address poolManager_, address hook_, address treasury_) Burner(pons_, poolManager_, hook_) {
        factory = msg.sender;
        treasury = treasury_;
    }

    /// ETH arrives from the escrow when fees are collected and from the curve when it gives change. Nobody else's money
    /// is taken: whoever wants to add to the burn queue calls `feed`.
    receive() external payable {
        if (msg.sender != address(escrow) && msg.sender != curve) revert Unexpected();
        // Outside a call of our own the curve pays for one reason: the launchpad's owner sent its fees out by hand.
        if (msg.sender == curve && !_locked()) _file(msg.value);
    }

    // ───────────────────────────── opening a bond ─────────────────────────────

    /// @notice A new coin: launches it with this bond as launcher and fee recipient, buys the bag on the curve and goes on
    ///         bail, all in the transaction the dev signed. The bag never passes through the dev's hands.
    function launch(NewCoin calldata c, Terms calldata terms, uint256 bagBps, uint256 cash_, address dev_)
        external
        payable
        lock
        returns (address coin_)
    {
        _onlyNew();
        if (bagBps < MIN_BAG_BPS || bagBps > MAX_BAG_BPS) revert BadBag();
        if (c.taxBps > MAX_TAX_BPS) revert BadTax();
        dev = dev_;

        uint256 fee = pons.launchFee();
        if (msg.value < fee + cash_) revert NotEnoughEth();
        (coin_, curve) = pons.launchToken{value: fee}(
            TokenParams({
                name: c.name,
                symbol: c.symbol,
                logo: c.logo,
                description: c.description,
                socials: Socials({x: c.x, chat: "", discord: "", website: c.website, farcaster: ""}),
                creatorFeeRecipient: address(this),
                creatorTaxBps: c.taxBps,
                buybackEnabled: false,
                expectedEconomics: c.expectedEconomics,
                salt: bytes32(uint256(uint160(address(this))))
            }),
            0,
            address(0),
            new address[](0)
        );
        coin = coin_;

        uint256 wanted = (ICoin(coin_).totalSupply() * bagBps) / BPS;
        uint256 cost = _costOnCurve(wanted, c.taxBps);
        if (msg.value < fee + cash_ + cost) revert NotEnoughEth();
        IPonsCurve(curve).buy{value: cost}(cost, wanted, address(this));

        _open(terms, ICoin(coin_).balanceOf(address(this)), cash_);
        // What the dev sent on top goes straight back.
        _send(dev_, msg.value - fee - cost - cash_);
    }

    /// The ETH that buys exactly `wanted` coins as the first buy on the curve, its fee and the coin's tax included.
    function _costOnCurve(uint256 wanted, uint256 taxBps) internal view returns (uint256) {
        (uint256 q, uint256 t) = IPonsCurve(curve).getReserves();
        uint256 net = Math.mulDivUp(q, wanted, t - wanted);
        return Math.mulDivUp(net, BPS, BPS - IPonsCurve(curve).feeBps() - taxBps);
    }

    /// @notice A coin that already trades: the factory has moved the bag here and passes on the terms. The bond waits for
    ///         the dev to make it the coin's fee recipient.
    function post(address coin_, Terms calldata terms, uint256 bag_, address dev_) external payable {
        _onlyNew();
        dev = dev_;
        coin = coin_;
        LaunchedToken memory t = pons.getLaunchedToken(coin_);
        if (t.creatorTaxBps > MAX_TAX_BPS) revert BadTax();
        curve = t.curve;
        _checkTerms(terms);
        _checkBag(bag_);
        if (msg.value > MAX_CASH) revert TooMuchCash();
        (kind, amount, bag, bagAtStart, cash) = (terms.kind, terms.amount, bag_, bag_, msg.value);
        status = Status.Opening;
    }

    /// @notice Starts the clock of an existing coin once the launchpad's own record names this bond. Anyone can call it.
    function begin() external lock {
        if (status != Status.Opening) revert WrongStatus();
        _checkRecord();
        IBailoSeat(factory).seat(coin);
        _open(Terms(kind, amount), bag, cash);
    }

    /// @notice The dev changes their mind before the clock has started: bag, cash and fee stream go back.
    function callOff() external lock onlyDev {
        if (status != Status.Opening) revert WrongStatus();
        _pull(false);
        owedCoins += bag;
        owedEth += cash + feesIn;
        (bag, cash, feesIn) = (0, 0, 0);
        _close();
    }

    /// @notice Post bail again, when Free: a new bag, a new promise, a new week.
    function renew(uint256 bag_, Terms calldata terms) external payable lock onlyDev {
        if (status != Status.Free) revert WrongStatus();
        _pull(false); // what came in while Free is the dev's, not the new round's
        _checkRecord();
        _checkBag(bag_);
        _open(terms, bag_, msg.value);
        if (!ICoin(coin).transferFrom(msg.sender, address(this), bag_)) revert TransferFailed();
    }

    /// @notice Take the fee stream back, when Free. Money already committed to the burn queue stays committed.
    function handBack() external lock onlyDev {
        if (status != Status.Free) revert WrongStatus();
        _pull(false);
        _close();
    }

    function _onlyNew() internal view {
        if (msg.sender != factory) revert OnlyFactory();
        if (status != Status.None) revert AlreadyOpen();
    }

    function _open(Terms memory terms, uint256 bag_, uint256 cash_) internal {
        _checkTerms(terms);
        if (cash_ > MAX_CASH) revert TooMuchCash();
        (kind, amount, bag, bagAtStart, cash) = (terms.kind, terms.amount, bag_, bag_, cash_);
        (kept, strikes) = (0, 0);
        round += 1;
        status = Status.Bail;
        openedAt = uint40(block.timestamp);
        nextHearing = uint40(_hearingAfter(block.timestamp + NOTICE - 1));
        emit Opened(round, terms.kind, terms.amount, bag_, cash_, nextHearing);
    }

    function _close() internal {
        status = Status.Closed;
        emit ClosedBy(dev);
        // The launchpad's owner can have sent the stream elsewhere; then there is nothing to hand back.
        if (pons.getLaunchedToken(coin).creatorFeeRecipient == address(this)) {
            pons.transferCreatorFeeRecipient(coin, dev);
        }
    }

    function _checkTerms(Terms memory t) internal pure {
        if (t.kind == Kind.Show ? t.amount != 0 : t.amount < MIN_PROMISE) revert BadPromise();
    }

    function _checkBag(uint256 bag_) internal view {
        uint256 supply = ICoin(coin).totalSupply();
        if (bag_ * BPS < supply * MIN_BAG_BPS || bag_ * BPS > supply * MAX_BAG_BPS) revert BadBag();
    }

    /// The launchpad's own record has to agree before a clock starts.
    function _checkRecord() internal {
        LaunchedToken memory t = pons.getLaunchedToken(coin);
        if (t.creatorFeeRecipient != address(this)) revert FeesNotRouted();
        if (t.phase == GraduationPhase.Swept || t.phase == GraduationPhase.Rescued) revert NoMarket();
        (address to,, uint256 expiresAt) = pons.pendingCreatorFeeRecipient(coin);
        if (to != address(0) && block.timestamp <= expiresAt) revert RedirectWaiting();
        // The launchpad's own buy-and-lock would take fees out of the bail.
        if (t.buybackEnabled) pons.setBuybackEnabled(coin, false);
    }

    // ───────────────────────────── the dev ─────────────────────────────

    /// @notice Show up. It counts for the next 14:00 UTC, whenever the last hearing was called.
    function checkIn() external onlyDev {
        if (!_onBail()) revert NotOnBail();
        if (kind != Kind.Show) revert WrongPromise();
        uint256 hearing = nextSignIn();
        if (checkedIn[hearing]) revert AlreadyCheckedIn();
        checkedIn[hearing] = true;
        emit CheckedIn(hearing);
    }

    /// @notice The hearing a sign-in made right now would count for.
    function nextSignIn() public view returns (uint256) {
        return Math.max(_hearingAfter(block.timestamp), nextHearing);
    }

    /// @notice Add money that can cover a promise when the fees fall short.
    function topUp() external payable lock onlyDev {
        if (!_onBail()) revert NotOnBail();
        spare += msg.value;
        emit SpareChanged(spare);
    }

    /// @notice Take unused money back, at any time.
    function takeTopUp(uint256 value) external lock onlyDev {
        spare -= value;
        emit SpareChanged(spare);
        _send(msg.sender, value);
    }

    /// @notice Promise more. A promise can never go down.
    function raisePromise(uint128 amount_) external onlyDev {
        if (!_onBail()) revert NotOnBail();
        if (kind == Kind.Show) revert WrongPromise();
        if (amount_ <= amount) revert BadPromise();
        amount = amount_;
        emit PromiseRaised(amount_);
    }

    /// @notice Collect everything that was released.
    function claim() external lock onlyDev {
        (uint256 e, uint256 c) = (owedEth, owedCoins);
        (owedEth, owedCoins) = (0, 0);
        emit Claimed(e, c);
        if (c != 0 && !ICoin(coin).transfer(msg.sender, c)) revert TransferFailed();
        _send(msg.sender, e);
    }

    // ───────────────────────────── anyone ─────────────────────────────

    /// @notice Runs the next due hearing.
    ///
    ///         A hearing called late is no miss by itself. Sign-ins are stored per day, and a hearing judges the fees up to
    ///         its own time: a day late, half of what came in belongs to the next one. A money promise may draw on all of
    ///         it. Several money hearings called together can still fall differently than they would have one by one, so
    ///         the keeper calls them on the day.
    ///
    ///         If the launchpad holds fees this bond may collect and refuses to hand them over, or fees that cover the
    ///         promise wait for the launchpad's operator, the call reverts instead of deciding without them. Otherwise
    ///         anyone could call the hearing from inside a trade, while the curve's own lock is on, or right behind a buy
    ///         of one wei, and turn a kept promise into a miss. Anybody can run that operator. After `PATIENCE` a wallet's
    ///         own call goes ahead regardless, so a broken launchpad cannot hold a bag for ever.
    function hear() external lock returns (bool wasKept) {
        if (!_onBail()) revert NotOnBail();
        uint256 due = nextHearing;
        if (block.timestamp < due) revert TooEarly();
        // The launchpad's locks end with the transaction, so a wallet's own first call is never inside one. Only that may
        // go on without the fees.
        bool insist = block.timestamp < due + PATIENCE || msg.sender != tx.origin || msg.sender.code.length != 0;
        _pull(insist);

        uint256 part = (feesIn * 1 days) / (1 days + block.timestamp - due);
        uint256 x = amount;
        wasKept = kind == Kind.Show ? checkedIn[due] : feesIn + spare >= x;
        // A day is not missed for fees that are there and wait for the launchpad's operator.
        if (!wasKept && kind != Kind.Show && insist && feesIn + spare + _late() >= x) revert LaunchpadHoldsFees();
        nextHearing = uint40(due + 1 days);

        Answer memory a = Answer({
            due: uint40(due),
            at: uint40(block.timestamp),
            round: round,
            kept: wasKept,
            fees: uint96(part),
            promised: 0,
            toDev: 0,
            clerk: msg.sender
        });
        if (wasKept) {
            _keep(a, part, x);
        } else {
            _miss(a, part);
        }
    }

    function _keep(Answer memory a, uint256 part, uint256 x) internal {
        uint256 fromFees = Math.min(x, feesIn);
        uint256 left = part > fromFees ? part - fromFees : 0;
        uint256 cut = (left * CUT_BPS) / BPS;
        feesIn -= fromFees + left;
        spare -= x - fromFees;
        if (kind == Kind.Buyback) queue += x;
        else chest += x;

        // Dividing by what is still to come leaves nothing behind at the seventh.
        uint256 coins = bag / (HEARINGS - kept);
        uint256 eth = cash / (HEARINGS - kept);
        bag -= coins;
        cash -= eth;
        owedCoins += coins;
        owedEth += eth + left - cut;

        strikes = 0;
        kept += 1;
        status = Status.Bail;
        a.fees = uint96(Math.max(part, fromFees));
        a.promised = uint96(x);
        a.toDev = uint96(left - cut);
        _answers.push(a);
        emit Heard(a.round, a.due, true, a.fees, x, left - cut, cut, coins, a.clerk);
        if (kept == HEARINGS) _free();
        _send(treasury, cut);
    }

    function _free() internal {
        status = Status.Free;
        // Free means free: what is still here of the fees and the top-up is the dev's.
        owedEth += feesIn + spare;
        (feesIn, spare) = (0, 0);
        // The chest was promised to the coin, not to the dev. A former chest still on its way joins it.
        if (chest != 0) {
            _drip();
            dripLeft += chest;
            chest = 0;
            (dripParts, dripAt) = (uint8(CHEST_PARTS), uint40(block.timestamp));
        }
        emit Freed(round);
    }

    function _miss(Answer memory a, uint256 part) internal {
        strikes += 1;
        _answers.push(a);
        emit Heard(a.round, a.due, false, a.fees, 0, 0, 0, 0, a.clerk);
        if (strikes == 1) {
            status = Status.Warned;
            feesIn -= part;
            queue += part;
            return;
        }
        status = Status.Burned;
        uint256 toQueue = feesIn + cash + chest + dripLeft;
        queue += toQueue;
        owedEth += spare;
        (feesIn, cash, chest, dripLeft, dripParts, spare, bag) = (0, 0, 0, 0, 0, 0, 0);
        // The rest of the bag, and any coins a stranger sent here.
        uint256 coins = ICoin(coin).balanceOf(address(this)) - owedCoins;
        coinsBurned += coins;
        emit BagBurned(coins, toQueue);
        ICoin(coin).burn(coins);
    }

    /// @notice Pulls in the fees the launchpad lets this bond collect.
    function sweep() external lock returns (uint256 got) {
        return _pull(false);
    }

    /// @notice Runs the next slice of the burn queue: buys the coin and burns it. At most one slice in ten minutes.
    function burnSlice() external lock returns (uint256 spent, uint256 coins) {
        if (block.timestamp < uint256(lastSlice) + SLICE_GAP) revert TooSoon();
        _drip();
        // ETH that arrived without being a fee, a top-up or a feed is nobody's: it burns too.
        uint256 stray = address(this).balance - (feesIn + spare + cash + chest + dripLeft + queue + owedEth);
        uint256 budget = queue + stray;
        if (budget == 0) revert NothingToBurn();
        lastSlice = uint40(block.timestamp);
        (spent, coins) = _buyAndBurn(coin, budget);
        // The coin is between its curve and its pool, or its market is over.
        if (spent == 0) revert NoMarket();
        queue = budget - spent;
        ethBurned += spent;
        coinsBurned += coins;
        _slices.push(Slice(uint40(block.timestamp), uint96(spent), uint112(coins)));
        emit SliceBurned(spent, coins);
    }

    /// @notice Adds ETH to the burn queue. It cannot come back: it can only buy this coin and burn it.
    function feed() external payable lock {
        if (status == Status.None) revert WrongStatus();
        queue += msg.value;
        emit Fed(msg.sender, msg.value);
    }

    // ───────────────────────────── inside ─────────────────────────────

    function _onBail() internal view returns (bool) {
        return status == Status.Bail || status == Status.Warned;
    }

    /// The first 14:00 UTC after `t`.
    function _hearingAfter(uint256 t) internal pure returns (uint256) {
        return ((t + 1 days - HOUR) / 1 days) * 1 days + HOUR;
    }

    /// Collects what the launchpad lets this bond collect and files it by status. Only what the escrow pays out counts as
    /// fees, measured on this contract's own balance.
    function _pull(bool insist) internal returns (uint256 got) {
        Market memory m = _market(coin);
        (uint256 ready,,) = _waiting(coin, m);
        if (ready != 0) {
            if (m.phase == GraduationPhase.NotGraduated) {
                try IPonsCurve(m.curve).sweepFees(0) {}
                catch {
                    if (insist) revert LaunchpadHoldsFees();
                }
            } else {
                try IPonsHook(hook).sweepPoolFees(keccak256(abi.encode(m.key)), 0, 0) {}
                catch {
                    if (insist) revert LaunchpadHoldsFees();
                }
            }
        }
        if (escrow.balanceOf(address(this)) != 0) {
            uint256 before = address(this).balance;
            try escrow.claim() returns (uint256) {}
            catch {
                if (insist) revert LaunchpadHoldsFees();
            }
            got = address(this).balance - before;
        }
        if (got != 0) _file(got);
    }

    function _file(uint256 got) internal {
        emit FeesLanded(got);
        if (status == Status.Burned) queue += got;
        else if (status == Status.Free || status == Status.Closed) owedEth += got;
        else feesIn += got;
    }

    function _usedShare(address coin_) internal view override returns (uint256) {
        return IBailoSeat(factory).usedShare(coin_);
    }

    function _noteShare(address coin_, uint256 share) internal override {
        IBailoSeat(factory).noteShare(coin_, share);
    }

    /// Creator fees that only the launchpad's operator can land, in ETH. Those taken in the coin count for what they would
    /// bring at the price of this moment.
    function _late() internal view returns (uint256) {
        Market memory m = _market(coin);
        (, uint256 later, uint256 inCoin) = _waiting(coin, m);
        return later + Math.mulDiv(inCoin, _price(m), PRICE_ONE);
    }

    /// Moves the due daily parts of a former chest into the burn queue.
    function _drip() internal {
        if (dripParts == 0) return;
        uint256 due = Math.min((block.timestamp - dripAt) / 1 days, dripParts);
        if (due == 0) return;
        uint256 out = (dripLeft * due) / dripParts;
        dripLeft -= out;
        queue += out;
        dripParts -= uint8(due);
        dripAt += uint40(due * 1 days);
    }

    function _send(address to, uint256 value) internal {
        if (value == 0) return;
        (bool ok,) = to.call{value: value}("");
        if (!ok) revert TransferFailed();
    }

    // ───────────────────────────── reading ─────────────────────────────

    /// @notice Every hearing so far, oldest first.
    function answers() external view returns (Answer[] memory) {
        return _answers;
    }

    function sliceCount() external view returns (uint256) {
        return _slices.length;
    }

    /// @notice The newest `n` slices, newest first.
    function lastSlices(uint256 n) external view returns (Slice[] memory out) {
        uint256 total = _slices.length;
        out = new Slice[](Math.min(n, total));
        for (uint256 i; i < out.length; ++i) {
            out[i] = _slices[total - 1 - i];
        }
    }

    /// @notice The coin's market as a slice sees it: price (wei for one coin, times 1e18), ETH side, the launchpad's phase
    ///         and where the coin's creator fees go.
    function marketNow() external view returns (uint256 price, uint256 depth, GraduationPhase phase, address recipient) {
        Market memory m = _market(coin);
        return (_price(m), _depth(coin, m), m.phase, m.recipient);
    }

    /// @notice Creator fees that have not landed: `ready` the bond collects at the hearing, `later` and `inCoin` wait for the
    ///         launchpad's operator.
    function feesWaiting() external view returns (uint256 ready, uint256 later, uint256 inCoin) {
        (ready, later, inCoin) = _waiting(coin, _market(coin));
        ready += escrow.balanceOf(address(this));
    }
}
