// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ICoin} from "../src/interfaces/IPons.sol";
import {IPoolManager, PoolKey, SwapParams} from "../src/interfaces/IV4.sol";

/// @notice Not part of Bailo. A plain trader's swap on a graduated coin's pool, used by the fork tests and by the rehearsal
///         on a local copy of the chain to make ordinary volume. Exact input, which is what leaves fees in the coin.
contract PoolTrader {
    IPoolManager immutable pm;

    constructor(address pm_) {
        pm = IPoolManager(pm_);
    }

    function buy(PoolKey calldata key) external payable {
        pm.unlock(abi.encode(key, true, -int256(msg.value), msg.sender));
    }

    /// Exact output: the launchpad's fee stays in ETH. What is left of the ETH goes back.
    function buyExactly(PoolKey calldata key, uint256 coins) external payable {
        pm.unlock(abi.encode(key, true, int256(coins), msg.sender));
        (bool ok,) = msg.sender.call{value: address(this).balance}("");
        require(ok, "change");
    }

    /// Approve this contract first.
    function sell(PoolKey calldata key, uint256 coins) external {
        ICoin(key.currency1).transferFrom(msg.sender, address(this), coins);
        pm.unlock(abi.encode(key, false, -int256(coins), msg.sender));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm), "pm");
        (PoolKey memory key, bool buying, int256 amount, address to) = abi.decode(data, (PoolKey, bool, int256, address));
        uint160 limit = buying ? 4295128740 : 1461446703485210103287273052203988822378723970341;
        int256 delta = pm.swap(key, SwapParams(buying, amount, limit), "");
        (int128 eth, int128 coin) = (int128(delta >> 128), int128(delta));
        if (buying) {
            pm.sync(address(0));
            pm.settle{value: uint256(uint128(-eth))}();
            pm.take(key.currency1, to, uint256(uint128(coin)));
        } else {
            pm.sync(key.currency1);
            ICoin(key.currency1).transfer(address(pm), uint256(uint128(-coin)));
            pm.settle();
            pm.take(address(0), to, uint256(uint128(eth)));
        }
        return "";
    }

    receive() external payable {}
}
