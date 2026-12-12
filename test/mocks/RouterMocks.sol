// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {WeepholeRouter} from "../../src/WeepholeRouter.sol";

contract MockCoin is ERC20 {
    constructor(address holder, uint256 supply) ERC20("Mock Coin", "MOCK") {
        _mint(holder, supply);
    }
}

/// @notice Token that keeps 1% of every transfer (the router refuses it: InexactPull).
contract TaxedCoin is ERC20 {
    constructor(address holder, uint256 supply) ERC20("Taxed Coin", "TAX") {
        _mint(holder, supply);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 cut = value / 100;
            super._update(from, address(0xdead), cut);
            super._update(from, to, value - cut);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @notice Token whose `transferFrom` never lowers the allowance it uses.
contract StickyAllowanceCoin is ERC20 {
    constructor(address holder, uint256 supply) ERC20("Sticky Coin", "STICK") {
        _mint(holder, supply);
    }

    function _spendAllowance(address owner, address spender, uint256 value) internal view override {
        require(allowance(owner, spender) >= value, "allowance");
    }
}

contract MockPass {
    mapping(address => bool) public pro;
    bool public broken;

    function setPro(address account, bool yes) external {
        pro[account] = yes;
    }

    function setBroken(bool yes) external {
        broken = yes;
    }

    function isPro(address account) external view returns (bool) {
        require(!broken, "pass down");
        return pro[account];
    }
}

/// @notice The arithmetic of PonsV2BondingCurve for an ETH launch, in its own order (verified source on Sourcify):
///         a buy pays every fee off the input and is priced on the rest, a fill past the sellable allocation is
///         clamped and the unused ETH refunded to the caller, the minimum bounds the price; a sell is priced first and
///         the fees come off the output; sells close when nothing is left to buy.
contract MockPonsCurve {
    uint256 internal constant BASIS_POINTS = 10_000;

    IERC20 public immutable token;
    uint256 public immutable phantomQuote;
    uint256 public immutable reservedTokens;
    uint256 public feeBps = 100;
    uint256 public creatorTaxBps;
    mapping(address => uint256) public snipeTaxBps;

    uint256 public trackedQuote;
    uint256 public trackedTokens;
    uint256 public feeBalance;

    error CurveGraduated();
    error ZeroAmount();
    error ZeroAddress();
    error SlippageExceeded(uint256 actual, uint256 minimum);
    error NativeValueMismatch(uint256 supplied, uint256 expected);
    error TransferFailed();

    event CurveBuyRefunded(address indexed buyer, uint256 refund);

    constructor(IERC20 token_, uint256 phantomQuote_, uint256 reservedTokens_) {
        token = token_;
        phantomQuote = phantomQuote_;
        reservedTokens = reservedTokens_;
    }

    /// @dev Called once after the supply was minted to this curve.
    function init() external {
        trackedTokens = token.balanceOf(address(this));
    }

    function setCreatorTaxBps(uint256 bps) external {
        creatorTaxBps = bps;
    }

    function setSnipeTaxBps(address recipient, uint256 bps) external {
        snipeTaxBps[recipient] = bps;
    }

    function getReserves() public view returns (uint256 quoteReserve, uint256 tokenReserve) {
        return (phantomQuote + trackedQuote - feeBalance, trackedTokens);
    }

    function sellableTokens() public view returns (uint256) {
        return trackedTokens > reservedTokens ? trackedTokens - reservedTokens : 0;
    }

    function readyToGraduate() public view returns (bool) {
        return sellableTokens() == 0;
    }

    function currentSnipeTaxBps(address recipient) public view returns (uint256) {
        return snipeTaxBps[recipient];
    }

    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient) external payable returns (uint256 tokensOut) {
        if (recipient == address(0)) revert ZeroAddress();
        if (msg.value != quoteIn) revert NativeValueMismatch(msg.value, quoteIn);
        if (quoteIn == 0) revert ZeroAmount();
        (uint256 q, uint256 t) = getReserves();

        uint256 snipe = snipeTaxBps[recipient];
        uint256 maxSnipe = BASIS_POINTS - feeBps - creatorTaxBps - 100;
        if (snipe > maxSnipe) snipe = maxSnipe;
        uint256 rate = feeBps + creatorTaxBps + snipe;

        uint256 spent = quoteIn;
        uint256 fees = (spent * feeBps) / BASIS_POINTS + (spent * creatorTaxBps) / BASIS_POINTS + (spent * snipe) / BASIS_POINTS;
        tokensOut = ((spent - fees) * t) / (q + spent - fees);

        uint256 sellable = sellableTokens();
        if (sellable == 0) revert CurveGraduated();
        if (tokensOut > sellable) {
            tokensOut = sellable;
            uint256 net = (sellable * q) / (t - sellable) + 1;
            uint256 grossed = (net * BASIS_POINTS + (BASIS_POINTS - rate) - 1) / (BASIS_POINTS - rate);
            spent = grossed < quoteIn ? grossed : quoteIn;
            fees = (spent * feeBps) / BASIS_POINTS + (spent * creatorTaxBps) / BASIS_POINTS + (spent * snipe) / BASIS_POINTS;
        }
        if (spent * minTokensOut > quoteIn * tokensOut) revert SlippageExceeded(tokensOut, minTokensOut);

        feeBalance += fees;
        trackedQuote += spent;
        trackedTokens -= tokensOut;
        require(token.transfer(recipient, tokensOut), "transfer");

        uint256 refund = quoteIn - spent;
        if (refund != 0) {
            emit CurveBuyRefunded(msg.sender, refund);
            (bool sent,) = payable(msg.sender).call{value: refund}("");
            if (!sent) revert TransferFailed();
        }
    }

    function sell(uint256 tokensIn, uint256 minQuoteOut, address recipient) external returns (uint256 quoteOut) {
        if (readyToGraduate()) revert CurveGraduated();
        if (tokensIn == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        (uint256 q, uint256 t) = getReserves();
        require(token.transferFrom(msg.sender, address(this), tokensIn), "pull");

        uint256 gross = (tokensIn * q) / (t + tokensIn);
        uint256 fees = (gross * feeBps) / BASIS_POINTS + (gross * creatorTaxBps) / BASIS_POINTS;
        quoteOut = gross - fees;
        if (quoteOut < minQuoteOut) revert SlippageExceeded(quoteOut, minQuoteOut);

        feeBalance += fees;
        trackedQuote -= quoteOut;
        trackedTokens += tokensIn;
        (bool sent,) = payable(recipient).call{value: quoteOut}("");
        if (!sent) revert TransferFailed();
    }
}

/// @notice A hostile "curve". Each mode breaks one promise the router must not rely on.
contract HostileCurve {
    enum Mode {
        ReenterBuy, // calls router.buy during the trade
        ReenterSell, // calls router.sell during the trade
        ReenterSweep, // calls router.sweep during the trade
        ReenterSweepToken, // calls router.sweepToken during the trade
        LieOnBuy, // reports a large output, sends no coins
        KeepHalfTokens, // a sell pulls only half of what was approved
        PayNothing, // a sell takes the coins and pays no ETH
        ShortBuy, // a buy sends fewer coins than the price bound allows
        PullLater // pays a fair sell, then tries to pull again with any allowance left
    }

    Mode public mode;
    WeepholeRouter public router;
    IERC20 public token;
    bool public reentryReverted;
    bytes public reentryError;

    constructor(WeepholeRouter router_, IERC20 token_) {
        router = router_;
        token = token_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function _reenter(bytes memory data, uint256 value) internal {
        (bool ok, bytes memory ret) = address(router).call{value: value}(data);
        reentryReverted = !ok;
        reentryError = ret;
    }

    function _tryReentry(uint256 value) internal returns (bool tried) {
        if (mode == Mode.ReenterBuy) {
            _reenter(abi.encodeCall(WeepholeRouter.buy, (address(this), address(token), 1, address(this), type(uint256).max)), value);
        } else if (mode == Mode.ReenterSell) {
            _reenter(abi.encodeCall(WeepholeRouter.sell, (address(this), address(token), 1, 1, address(this), type(uint256).max)), 0);
        } else if (mode == Mode.ReenterSweep) {
            _reenter(abi.encodeCall(WeepholeRouter.sweep, ()), 0);
        } else if (mode == Mode.ReenterSweepToken) {
            _reenter(abi.encodeCall(WeepholeRouter.sweepToken, (address(token))), 0);
        } else {
            return false;
        }
        return true;
    }

    function buy(uint256 quoteIn, uint256, address recipient) external payable returns (uint256) {
        if (_tryReentry(quoteIn / 2)) {
            // After the attempt, behave like an honest fixed-price curve so the outer trade can finish.
            token.transfer(recipient, quoteIn * 1000);
            return quoteIn * 1000;
        }
        if (mode == Mode.LieOnBuy) return type(uint128).max;
        if (mode == Mode.ShortBuy) {
            token.transfer(recipient, 1);
            return type(uint128).max;
        }
        token.transfer(recipient, quoteIn * 1000);
        return quoteIn * 1000;
    }

    function sell(uint256 tokensIn, uint256, address recipient) external returns (uint256 quoteOut) {
        if (mode == Mode.KeepHalfTokens) {
            token.transferFrom(msg.sender, address(this), tokensIn / 2);
        } else {
            token.transferFrom(msg.sender, address(this), tokensIn);
        }
        _tryReentry(0);
        if (mode == Mode.PayNothing) return type(uint128).max;
        quoteOut = tokensIn / 1e9;
        (bool sent,) = payable(recipient).call{value: quoteOut}("");
        require(sent, "pay");
        if (mode == Mode.PullLater) {
            // Whatever allowance is left must be zero by the time the router returns; this pull happens inside the
            // call and can only take what the seller already handed over.
            try token.transferFrom(msg.sender, address(this), 1) {} catch {}
        }
    }

    function pullAgain(address from, uint256 amount) external returns (bool) {
        return token.transferFrom(from, address(this), amount);
    }

    receive() external payable {}
}

/// @notice Caller that refuses ETH (a buy's refund, a sell's proceeds).
contract NoEthCaller {
    WeepholeRouter public router;

    constructor(WeepholeRouter router_) {
        router = router_;
    }

    function buy(address curve, address token, uint256 minTokensOut, address recipient) external payable {
        router.buy{value: msg.value}(curve, token, minTokensOut, recipient, block.timestamp);
    }

    receive() external payable {
        revert("no eth");
    }
}

/// @notice Sends its whole balance to a target that has no payable entry point.
contract ForceSender {
    constructor() payable {}

    function boom(address payable target) external {
        selfdestruct(target);
    }
}
