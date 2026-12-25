// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FeePolicySnapshot, GraduationPhase, LaunchedToken, TokenParams} from "../../src/interfaces/IPons.sol";

/// A small stand-in for the launchpad, so that thousands of random stories can run in seconds. It copies the parts a bond
/// leans on: a constant-product curve that keeps its fees, a lock on every trade, an escrow with one balance per
/// recipient, and the record of who gets a coin's fees. The fork tests run against the real contracts.
contract MockCoin {
    string public name;
    string public symbol;
    string public logo;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory n, string memory s, string memory l, address to) {
        (name, symbol, logo) = (n, s, l);
        totalSupply = 1e27;
        balanceOf[to] = 1e27;
    }

    function transfer(address to, uint256 v) external returns (bool) {
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }

    function approve(address who, uint256 v) external returns (bool) {
        allowance[msg.sender][who] = v;
        return true;
    }

    function transferFrom(address from, address to, uint256 v) external returns (bool) {
        allowance[from][msg.sender] -= v;
        balanceOf[from] -= v;
        balanceOf[to] += v;
        return true;
    }

    function burn(uint256 v) external {
        balanceOf[msg.sender] -= v;
        totalSupply -= v;
    }
}

contract MockEscrow {
    mapping(address => uint256) public balanceOf;
    bool public broken;
    bool locked;

    function setBroken(bool b) external {
        broken = b;
    }

    function credit(address who) external payable {
        balanceOf[who] += msg.value;
    }

    function claim() external returns (uint256 v) {
        require(!locked && !broken, "escrow locked");
        locked = true;
        v = balanceOf[msg.sender];
        balanceOf[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: v}("");
        require(ok, "refused");
        locked = false;
    }
}

contract MockCurve {
    MockCoin public token;
    MockEscrow public escrow;
    address public recipient;
    uint256 public q = 1.68 ether;
    uint256 public t = 1e27;
    uint256 public quoteFeeBalance;
    uint256 public creatorTaxBalance;
    uint256 public buybackQuoteBalance;
    uint16 public taxBps;
    uint16 public constant feeBps = 100;
    bool public graduated;
    bool locked;
    address immutable factory = msg.sender;

    modifier guard() {
        require(!locked, "curve locked");
        locked = true;
        _;
        locked = false;
    }

    constructor(MockEscrow e, address r, uint16 tax) {
        (escrow, recipient, taxBps) = (e, r, tax);
    }

    function init(MockCoin c) external {
        token = c;
    }

    function setRecipient(address r) external {
        require(msg.sender == factory);
        recipient = r;
    }

    function setGraduated(bool g) external {
        graduated = g;
    }

    function getReserves() external view returns (uint256, uint256) {
        return (q, t);
    }

    function buy(uint256 quoteIn, uint256 minOut, address to) external payable guard returns (uint256 out) {
        require(msg.value == quoteIn && !graduated, "closed");
        uint256 fee = quoteIn / 100;
        uint256 tax = (quoteIn * taxBps) / 10_000;
        uint256 net = quoteIn - fee - tax;
        out = (net * t) / (q + net);
        require(out >= minOut, "slippage");
        q += net;
        t -= out;
        quoteFeeBalance += fee;
        creatorTaxBalance += tax;
        token.transfer(to, out);
    }

    function sell(uint256 coins, address to) external guard returns (uint256 out) {
        require(!graduated, "closed");
        token.transferFrom(msg.sender, address(this), coins);
        uint256 gross = (coins * q) / (t + coins);
        uint256 fee = gross / 100;
        uint256 tax = (gross * taxBps) / 10_000;
        out = gross - fee - tax;
        q -= gross;
        t += coins;
        quoteFeeBalance += fee;
        creatorTaxBalance += tax;
        (bool ok,) = to.call{value: out}("");
        require(ok, "refused");
    }

    /// Fees out of thin air, for stories told in fees.
    function addFees() external payable {
        creatorTaxBalance += msg.value;
    }

    function sweepFees(uint256) external guard {
        require(msg.sender == recipient && !graduated, "not yours");
        uint256 keep = (quoteFeeBalance * 7000) / 10_000;
        uint256 value = keep + creatorTaxBalance;
        quoteFeeBalance = 0;
        creatorTaxBalance = 0;
        escrow.credit{value: value}(recipient);
    }
}

contract MockPons {
    MockEscrow public immutable feeEscrow = new MockEscrow();
    uint256 public constant launchFee = 0.0005 ether;
    address public constant locker = address(0x10cc);
    address public constant positionManager = address(0x9051);
    mapping(address => LaunchedToken) records;
    mapping(address => address) public redirectTo;
    mapping(address => uint256) public redirectAt;

    function previewLaunchEconomics(uint256, address) external pure returns (bytes32) {
        return bytes32(uint256(1));
    }

    function launchToken(TokenParams calldata p, uint256, address, address[] calldata)
        external
        payable
        returns (address, address)
    {
        require(msg.value == launchFee, "fee");
        MockCurve c = new MockCurve(feeEscrow, p.creatorFeeRecipient, p.creatorTaxBps);
        MockCoin t = new MockCoin(p.name, p.symbol, p.logo, address(c));
        c.init(t);
        LaunchedToken storage r = records[address(t)];
        (r.token, r.curve, r.deployer, r.creatorFeeRecipient) = (address(t), address(c), msg.sender, p.creatorFeeRecipient);
        (r.creatorTaxBps, r.buybackEnabled, r.exists) = (p.creatorTaxBps, p.buybackEnabled, true);
        return (address(t), address(c));
    }

    function getLaunchedToken(address token) external view returns (LaunchedToken memory) {
        return records[token];
    }

    function getLaunchFeePolicy(address) external pure returns (FeePolicySnapshot memory p) {
        p.protocolFeeShareBps = 3000;
        p.hookFeeBps = 100;
    }

    function transferCreatorFeeRecipient(address token, address to) external {
        require(msg.sender == records[token].creatorFeeRecipient, "not yours");
        _route(token, to);
    }

    function setBuybackEnabled(address token, bool on) external {
        require(msg.sender == records[token].creatorFeeRecipient, "not yours");
        records[token].buybackEnabled = on;
    }

    // what the launchpad's owner can do
    function announceRedirect(address token, address to) external {
        (redirectTo[token], redirectAt[token]) = (to, block.timestamp + 3 days);
    }

    function executeRedirect(address token) external {
        require(block.timestamp >= redirectAt[token], "too early");
        _route(token, redirectTo[token]);
        redirectTo[token] = address(0);
    }

    function pendingCreatorFeeRecipient(address token) external view returns (address, uint256, uint256) {
        return (redirectTo[token], redirectAt[token], redirectAt[token] + 7 days);
    }

    function setPhase(address token, GraduationPhase phase) external {
        records[token].phase = phase;
    }

    function _route(address token, address to) internal {
        records[token].creatorFeeRecipient = to;
        MockCurve(records[token].curve).setRecipient(to);
    }
}
