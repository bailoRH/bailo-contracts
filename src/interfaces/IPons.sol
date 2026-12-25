// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// The launchpad's V2 contracts as Bailo uses them. Signatures and struct layouts are taken from the verified source
/// of its launch factory (0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e, chain 4663). Only what Bailo calls is declared.

/// Where a coin is in its life on the launchpad.
///   0  on the bonding curve
///   1  curve swept, pool not created yet: for this short window neither venue trades
///   2  on its Uniswap v4 pool, with the launchpad's hook
///   3  rescued by the launchpad's owner: the coin's market is over
enum GraduationPhase {
    NotGraduated,
    Swept,
    PoolCreated,
    Rescued
}

struct LaunchedToken {
    address token;
    address curve;
    address deployer;
    address creatorFeeRecipient;
    address pairToken; // the zero address means ETH
    uint256 graduationThreshold;
    uint24 poolFee;
    int24 tickSpacing;
    uint16 creatorTaxBps;
    bool buybackEnabled;
    GraduationPhase phase;
    uint256 sweptQuote;
    uint256 sweptTokens;
    uint256 sweptAt;
    bool exists;
}

struct FeePolicySnapshot {
    address protocolFeeRecipient;
    uint16 protocolFeeShareBps;
    uint16 buybackBurnBps;
    uint16 hookFeeBps;
    uint16 maxInternalPriceImpactBps;
}

/// The five links a coin carries. The second slot belongs to the launchpad; Bailo leaves it empty.
struct Socials {
    string x;
    string chat;
    string discord;
    string website;
    string farcaster;
}

struct TokenParams {
    string name;
    string symbol;
    string logo;
    string description;
    Socials socials;
    address creatorFeeRecipient;
    uint16 creatorTaxBps;
    bool buybackEnabled;
    bytes32 expectedEconomics;
    bytes32 salt;
}

interface IPonsFactory {
    function launchFee() external view returns (uint256);

    /// Pins every owner-set term a launch would lock in, so a change cannot land underneath a launch in flight.
    function previewLaunchEconomics(uint256 launchConfigId, address pairToken) external view returns (bytes32);

    /// The caller becomes the coin's launcher. Launcher and fee recipient skip the opening snipe tax.
    function launchToken(TokenParams calldata params, uint256 launchConfigId, address pairToken, address[] calldata exempt)
        external
        payable
        returns (address token, address curve);

    function getLaunchedToken(address token) external view returns (LaunchedToken memory);

    function getLaunchFeePolicy(address token) external view returns (FeePolicySnapshot memory);

    /// Only the coin's current fee recipient may call this. It takes effect at once.
    function transferCreatorFeeRecipient(address token, address newRecipient) external;

    /// A change the launchpad's owner has proposed for a coin's fee recipient. Anyone can execute it between
    /// `effectiveAt` and `expiresAt`, and the current recipient cannot stop it.
    function pendingCreatorFeeRecipient(address token)
        external
        view
        returns (address newRecipient, uint256 effectiveAt, uint256 expiresAt);

    /// Only the current fee recipient may switch the launchpad's own buy-and-lock on or off.
    function setBuybackEnabled(address token, bool enabled) external;

    function feeEscrow() external view returns (address);

    /// Holds every graduated coin's pool position, for good.
    function locker() external view returns (address);

    function positionManager() external view returns (address);
}

interface IPonsLocker {
    function lockedPositions(address token) external view returns (uint256 tokenId);
}

interface IPonsCurve {
    /// `msg.value` must equal `quoteIn`. What cannot be filled is sent back to the caller.
    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient) external payable returns (uint256 tokensOut);

    /// Sends the fees waiting in the curve to the escrow, for whoever is the recipient at that moment. Open to the
    /// launchpad's sweep operator and to the current fee recipient.
    function sweepFees(uint256 minBuybackTokensOut) external;

    function getReserves() external view returns (uint256 quoteReserve, uint256 tokenReserve);

    function feeBps() external view returns (uint16);

    function quoteFeeBalance() external view returns (uint256);

    function buybackQuoteBalance() external view returns (uint256);

    function creatorTaxBalance() external view returns (uint256);

    function graduated() external view returns (bool);
}

interface IPonsHook {
    /// Open to the sweep operator and to the pool's fee recipient. A recipient's call reverts whenever fees in the coin
    /// itself are waiting, because turning those into ETH is the operator's.
    function sweepPoolFees(bytes32 poolId, uint256 minConversionQuoteOut, uint256 minBuybackTokensOut) external;

    function pendingFees(bytes32 poolId, address currency) external view returns (uint256);

    function pendingCreatorTax(bytes32 poolId, address currency) external view returns (uint256);

    function pendingBuyback(bytes32 poolId, address currency) external view returns (uint256);
}

/// The escrow keeps one balance per recipient address, not per coin. That is why every coin has its own bond.
interface IPonsFeeEscrow {
    function claim() external returns (uint256 amount);

    function balanceOf(address recipient) external view returns (uint256);
}

interface ICoin {
    function name() external view returns (string memory);

    function symbol() external view returns (string memory);

    function logo() external view returns (string memory);

    function burn(uint256 value) external;

    function balanceOf(address account) external view returns (uint256);

    function totalSupply() external view returns (uint256);

    function transfer(address to, uint256 value) external returns (bool);

    function transferFrom(address from, address to, uint256 value) external returns (bool);
}
