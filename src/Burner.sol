// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "./lib/Math.sol";
import {
    IPonsFactory,
    IPonsCurve,
    IPonsHook,
    IPonsLocker,
    IPonsFeeEscrow,
    ICoin,
    LaunchedToken,
    FeePolicySnapshot,
    GraduationPhase
} from "./interfaces/IPons.sol";
import {IPoolManager, IPositionManager, IUnlockCallback, PoolKey, SwapParams} from "./interfaces/IV4.sol";

/// @title  Burner
/// @notice The part of a bond that buys its coin and burns what it bought, one slice at a time, on the launchpad's
///         curve before graduation and on its Uniswap v4 pool after it.
///
///         Anyone may trigger a slice, so a slice has to be safe to trigger. It is, because it is small: it spends at
///         most four fifths of the part of a trade's cost that nobody gets back, the launchpad's own cut of its fee. On a
///         constant-product market a buy of that size moves the price by twice that share, which is less than what a
///         round trip costs even a trader who is also paid the coin's fees. Buying ahead of a slice and selling behind
///         it loses money, whoever does it. With the launchpad's terms of today that is 0.24% of the ETH side and a
///         price move of 0.48%.
///
///         On a pool, the ETH side is counted from the launchpad's own position only: the full-range one it minted at
///         graduation and locked for good. Liquidity anyone else lays round the price and lifts again inside one
///         transaction is never counted.
///
///         The slice logic is BurnDesk's, a contract of ours with four reviews behind it, cut down to ETH pairs.
abstract contract Burner is IUnlockCallback {
    IPonsFactory public immutable pons;
    IPonsFeeEscrow public immutable escrow;
    IPoolManager public immutable poolManager;
    address public immutable hook;
    IPonsLocker public immutable locker;
    IPositionManager public immutable positions;

    /// The most one slice takes of a market's ETH side: 0.24% moves the price by less than 0.5%.
    uint256 public constant MAX_SLICE_BPS = 24;
    /// The least, for a market where the launchpad keeps next to nothing.
    uint256 public constant MIN_SLICE_BPS = 5;
    uint256 internal constant SLICE_OF_COST_BPS = 8000;
    uint256 internal constant BPS = 10_000;
    /// A price is wei for one whole coin, times 1e18.
    uint256 internal constant PRICE_ONE = 1e36;
    /// v4's lowest usable square-root price: "any price" for a buy with ETH.
    uint160 internal constant SQRT_LIMIT_DOWN = 4295128740;

    /// What a slice needs to know about the coin's market at this moment.
    struct Market {
        GraduationPhase phase;
        address curve;
        address recipient;
        uint256 costBps; // the launchpad's fee and the coin's tax on a buy, together
        uint256 sliceBps;
        PoolKey key;
    }

    error NotPoolManager();
    error Slippage();

    constructor(address pons_, address poolManager_, address hook_) {
        pons = IPonsFactory(pons_);
        escrow = IPonsFeeEscrow(IPonsFactory(pons_).feeEscrow());
        poolManager = IPoolManager(poolManager_);
        hook = hook_;
        locker = IPonsLocker(IPonsFactory(pons_).locker());
        positions = IPositionManager(IPonsFactory(pons_).positionManager());
    }

    // ───────────────────────────── reading the market ─────────────────────────────

    function _market(address coin) internal view returns (Market memory m) {
        LaunchedToken memory t = pons.getLaunchedToken(coin);
        FeePolicySnapshot memory p = pons.getLaunchFeePolicy(coin);
        m.phase = t.phase;
        m.curve = t.curve;
        m.recipient = t.creatorFeeRecipient;
        uint256 fee = t.phase == GraduationPhase.NotGraduated ? IPonsCurve(t.curve).feeBps() : p.hookFeeBps;
        m.costBps = fee + t.creatorTaxBps;
        uint256 lost = (fee * p.protocolFeeShareBps) / BPS;
        m.sliceBps = Math.max(MIN_SLICE_BPS, Math.min(MAX_SLICE_BPS, (lost * SLICE_OF_COST_BPS) / BPS));
        m.key = PoolKey({currency0: address(0), currency1: coin, fee: t.poolFee, tickSpacing: t.tickSpacing, hooks: hook});
    }

    /// The pool's state in the manager's storage: its price is in the first word.
    function _sqrtPrice(PoolKey memory key) internal view returns (uint256) {
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), bytes32(uint256(6))));
        return uint256(uint160(uint256(poolManager.extsload(slot))));
    }

    /// Wei for one whole coin, times 1e18. Zero while the coin has no market.
    function _price(Market memory m) internal view returns (uint256) {
        if (m.phase == GraduationPhase.NotGraduated) {
            (uint256 q, uint256 t) = IPonsCurve(m.curve).getReserves();
            return t == 0 ? 0 : Math.mulDiv(q, PRICE_ONE, t);
        }
        if (m.phase != GraduationPhase.PoolCreated) return 0;
        uint256 sqrtP = _sqrtPrice(m.key);
        // coins per wei, scaled by 2^128
        uint256 ratio = sqrtP == 0 ? 0 : Math.mulDiv(sqrtP, sqrtP, 1 << 64);
        return ratio == 0 ? 0 : Math.mulDiv(1 << 128, PRICE_ONE, ratio);
    }

    /// The ETH side a slice is sized against.
    function _depth(address coin, Market memory m) internal view returns (uint256 depth) {
        if (m.phase == GraduationPhase.NotGraduated) {
            (depth,) = IPonsCurve(m.curve).getReserves();
        } else if (m.phase == GraduationPhase.PoolCreated) {
            uint256 sqrtP = _sqrtPrice(m.key);
            if (sqrtP != 0) depth = Math.mulDiv(positions.getPositionLiquidity(locker.lockedPositions(coin)), 1 << 96, sqrtP);
        }
    }

    /// Creator fees still inside the launchpad. `ready` is ETH the bond may collect by itself, `later` is ETH that waits
    /// for the launchpad's operator, `inCoin` is fees taken in the coin, which only the operator can turn into ETH.
    function _waiting(address coin, Market memory m) internal view returns (uint256 ready, uint256 later, uint256 inCoin) {
        uint256 keep = BPS - pons.getLaunchFeePolicy(coin).protocolFeeShareBps;
        uint256 inEth;
        bool blocked;
        if (m.phase == GraduationPhase.NotGraduated) {
            IPonsCurve c = IPonsCurve(m.curve);
            inEth = (c.quoteFeeBalance() * keep) / BPS + c.creatorTaxBalance();
            blocked = c.buybackQuoteBalance() != 0;
        } else if (m.phase == GraduationPhase.PoolCreated) {
            bytes32 id = keccak256(abi.encode(m.key));
            IPonsHook h = IPonsHook(hook);
            inEth = (h.pendingFees(id, address(0)) * keep) / BPS + h.pendingCreatorTax(id, address(0));
            inCoin = (h.pendingFees(id, coin) * keep) / BPS + h.pendingCreatorTax(id, coin);
            // The hook's own test, to the wei: it looks at the coin fee before the launchpad's share comes off.
            blocked = h.pendingFees(id, coin) != 0 || h.pendingCreatorTax(id, coin) != 0
                || h.pendingBuyback(id, address(0)) != 0;
        }
        if (m.recipient != address(this)) return (0, 0, 0);
        if (blocked) later = inEth;
        else ready = inEth;
    }

    // ───────────────────────────── one slice ─────────────────────────────

    /// Spends up to `budget` on the coin and burns what it bought. Zeros when the coin has no market right now.
    function _buyAndBurn(address coin, uint256 budget) internal returns (uint256 spent, uint256 burnt) {
        Market memory m = _market(coin);
        uint256 most = (_depth(coin, m) * m.sliceBps) / BPS;
        uint256 used = _usedShare(coin);
        uint256 chunk = Math.min(budget, most - (most * used) / 1e18);
        if (chunk == 0) return (0, 0);
        uint256 held = ICoin(coin).balanceOf(address(this));
        spent = m.phase == GraduationPhase.PoolCreated ? _buyOnPool(coin, m, chunk) : _buyOnCurve(m, chunk);
        if (spent == 0) return (0, 0);
        _noteShare(coin, used + (spent * 1e18) / most);
        burnt = ICoin(coin).balanceOf(address(this)) - held;
        ICoin(coin).burn(burnt);
    }

    /// One slice in ten minutes is all a coin gets, however many bonds it has. The factory keeps the count.
    function _usedShare(address coin) internal view virtual returns (uint256);
    function _noteShare(address coin, uint256 share) internal virtual;

    /// A curve that refuses the buy (it has sold out and waits to graduate) costs nothing. A buy that reaches the end of
    /// the curve is filled in part and the rest comes back.
    function _buyOnCurve(Market memory m, uint256 chunk) private returns (uint256 spent) {
        (uint256 q, uint256 t) = IPonsCurve(m.curve).getReserves();
        uint256 net = (chunk * (BPS - m.costBps)) / BPS;
        // What the curve's own formula gives for this buy, less a thousandth for rounding.
        uint256 minOut = (Math.mulDiv(net, t, q + net) * 999) / 1000;
        uint256 before = address(this).balance;
        try IPonsCurve(m.curve).buy{value: chunk}(chunk, minOut, address(this)) returns (uint256) {
            spent = before - address(this).balance;
        } catch {}
    }

    /// Asks the pool for an exact number of coins and caps what it may pay. Exact output keeps the launchpad's fee in
    /// ETH: a fee taken in the coin would be sold back into the pool later, and would block the bond from collecting.
    function _buyOnPool(address coin, Market memory m, uint256 chunk) private returns (uint256 spent) {
        uint256 price = _price(m);
        uint256 keep = BPS - m.costBps - m.sliceBps;
        for (uint256 i; i < 4; ++i) {
            uint256 out = (Math.mulDiv(chunk, PRICE_ONE, price) * keep) / BPS;
            if (out == 0) break;
            try poolManager.unlock(abi.encode(coin, out, chunk)) returns (bytes memory paid) {
                return abi.decode(paid, (uint256));
            } catch {
                chunk /= 2;
            }
        }
    }

    /// @notice The pool manager calls back here, and only for an `unlock` this contract asked for: swap, pay the ETH, take
    ///         the coins.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (address coin, uint256 coinsOut, uint256 maxIn) = abi.decode(data, (address, uint256, uint256));
        int256 delta = poolManager.swap(
            _market(coin).key,
            SwapParams({zeroForOne: true, amountSpecified: int256(coinsOut), sqrtPriceLimitX96: SQRT_LIMIT_DOWN}),
            ""
        );
        int128 ethDelta = int128(delta >> 128);
        int128 coinDelta = int128(delta);
        if (ethDelta > 0 || coinDelta < 0) revert Slippage();
        uint256 owed = uint256(uint128(-ethDelta));
        uint256 got = uint256(uint128(coinDelta));
        if (owed > maxIn || got < coinsOut) revert Slippage();
        poolManager.sync(address(0));
        poolManager.settle{value: owed}();
        poolManager.take(coin, address(this), got);
        return abi.encode(owed);
    }
}
