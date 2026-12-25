// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// The part of Uniswap v4 a buy needs. Layouts match v4-core.

struct PoolKey {
    address currency0; // ETH is the zero address and always sorts first
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified; // negative = exact input, positive = exact output
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);

    /// Returns a BalanceDelta: amount0 in the high 128 bits, amount1 in the low 128 bits. Negative means the caller
    /// owes the manager.
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);

    function sync(address currency) external;

    function settle() external payable returns (uint256);

    function take(address currency, address to, uint256 amount) external;

    /// Reads one storage word. Pool state lives in `_pools` at slot 6 (v4-core StateLibrary).
    function extsload(bytes32 slot) external view returns (bytes32 value);
}

interface IPositionManager {
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128 liquidity);
}

interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}
