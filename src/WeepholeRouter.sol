// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @dev A Pons v2 launch curve of an ETH launch (docs.ponsfamily.com/developers/trading; verified source
///      PonsV2BondingCurve.sol on Sourcify under the v2 launch factory). `quoteIn` must equal the value sent. A buy
///      larger than what is left fills the rest and refunds the difference to the caller in the same call.
interface IPonsCurve {
    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient) external payable returns (uint256 tokensOut);
    function sell(uint256 tokensIn, uint256 minQuoteOut, address recipient) external returns (uint256 quoteOut);
}

interface IWeepholePass {
    function isPro(address account) external view returns (bool);
}

/// @title WeepholeRouter
/// @notice Buys and sells a Pons launch-curve coin for the caller and takes the Weephole fee in ETH
///         (19-larpcheck-round2 C5; invariants in docs/proofs/trading.md).
///
///         The contract has no owner, no pause, no upgrade path and no setter. The treasury, the Pass contract and
///         both fee rates are fixed at deployment. It holds nothing between calls: a trade moves only what its caller
///         sent or approved, and every amount is measured from balance differences, never taken from a return value.
///
///         The curve address comes from the caller, as it does when a wallet calls a curve directly. Nothing here
///         relies on the curve being honest: a curve that lies about its output fails the minimum check, one that
///         calls back in hits the reentrancy guard, and no curve can reach funds of anyone but the caller of that
///         trade.
///
///         Pro rate: `pass.isPro(msg.sender)` read on chain. A signed rate from an attester would add a hot key, a
///         replay window and an expiry rule for a fact the Pass contract already stores; a failed read falls back to
///         the standard rate, so the Pass contract can never stop a trade.
contract WeepholeRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    /// @notice Upper bound of either fee rate, checked once in the constructor (1%).
    uint256 public constant MAX_FEE_BPS = 100;

    address public immutable treasury;
    IWeepholePass public immutable pass;
    uint256 public immutable feeBps;
    uint256 public immutable proFeeBps;

    event Bought(
        address indexed payer,
        address indexed token,
        address indexed recipient,
        address curve,
        uint256 ethSpent,
        uint256 fee,
        uint256 tokensOut,
        bool pro
    );
    event Sold(
        address indexed seller,
        address indexed token,
        address indexed recipient,
        address curve,
        uint256 tokensIn,
        uint256 ethOut,
        uint256 fee,
        bool pro
    );
    event Swept(address indexed asset, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error BadFee();
    error Expired();
    error SlippageExceeded(uint256 actual, uint256 minimum);
    error InexactPull(uint256 received, uint256 expected);
    error NoTokensReceived();
    error TransferFailed();
    error NotInTrade();
    error BadRecipient();

    constructor(address treasury_, address pass_, uint256 feeBps_, uint256 proFeeBps_) {
        if (treasury_ == address(0) || pass_ == address(0)) revert ZeroAddress();
        if (feeBps_ == 0 || feeBps_ > MAX_FEE_BPS || proFeeBps_ == 0 || proFeeBps_ > feeBps_) revert BadFee();
        treasury = treasury_;
        pass = IWeepholePass(pass_);
        feeBps = feeBps_;
        proFeeBps = proFeeBps_;
    }

    // ------------------------------------------------------------------ views

    /// @notice The fee rate `account` pays right now, in basis points.
    function feeBpsOf(address account) public view returns (uint256 bps, bool pro) {
        pro = _isPro(account);
        bps = pro ? proFeeBps : feeBps;
    }

    // ------------------------------------------------------------------ buy

    /// @notice Buys `token` from its Pons curve with the ETH sent. The fee comes off the ETH first; the rest goes to
    ///         the curve, which sends the coins straight to `recipient` (the curve keys its opening-seconds tax on the
    ///         recipient, so the coins never pass through this contract). ETH the curve does not use, and the fee on
    ///         that part, go back to the caller.
    /// @param minTokensOut Fewest coins for the whole amount sent. On a partial fill it bounds the price the same way
    ///        the curve does: coins received per ETH spent must not fall below `minTokensOut` per ETH offered.
    /// @return tokensOut Coins `recipient` received, measured from its balance.
    function buy(address curve, address token, uint256 minTokensOut, address recipient, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (curve == address(0) || token == address(0) || recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert BadRecipient();
        if (msg.value == 0 || minTokensOut == 0) revert ZeroAmount();

        uint256 fee;
        bool pro;
        {
            uint256 bps;
            (bps, pro) = feeBpsOf(msg.sender);
            fee = (msg.value * bps) / BPS;
        }

        uint256 spent;
        (tokensOut, spent) = _buyFromCurve(curve, token, msg.value - fee, minTokensOut, recipient);

        // The fee follows what was really spent, rounded down (the first division is the fee on the amount sent).
        // forge-lint: disable-next-line(divide-before-multiply)
        uint256 feeDue = spent == msg.value - fee ? fee : (fee * spent) / (msg.value - fee);

        // The event carries what was measured after the curve's call; the reentrancy guard keeps a curve from calling
        // back in to emit another.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Bought(msg.sender, token, recipient, curve, spent, feeDue, tokensOut, pro);
        _send(treasury, feeDue);
        // ETH the curve did not use, and the fee on that part.
        _send(msg.sender, msg.value - spent - feeDue);
    }

    /// @dev Sends `quoteIn` to the curve and returns the coins `recipient` received and the ETH the curve kept, both
    ///      measured from balances. Reverts when the price is worse than `minTokensOut` per `quoteIn`.
    function _buyFromCurve(address curve, address token, uint256 quoteIn, uint256 minTokensOut, address recipient)
        internal
        returns (uint256 tokensOut, uint256 spent)
    {
        // Everything this contract holds apart from `quoteIn`: the fee of this trade and any force-sent ETH. None of
        // it goes to the curve.
        uint256 kept = address(this).balance - quoteIn;
        uint256 tokensBefore = IERC20(token).balanceOf(recipient);

        // The return value is not used: the coins and the refund are measured below. The curve is the caller's choice
        // and receives only the caller's own ETH.
        // slither-disable-next-line unused-return,arbitrary-send-eth
        // forge-lint: disable-next-line(unused-return,arbitrary-send-eth)
        IPonsCurve(curve).buy{value: quoteIn}(quoteIn, minTokensOut, recipient);

        tokensOut = IERC20(token).balanceOf(recipient) - tokensBefore;
        if (tokensOut == 0) revert NoTokensReceived();
        // ETH back from the curve (a fill that reached the end of the curve) is not spent.
        spent = quoteIn - (address(this).balance - kept);
        if (spent * minTokensOut > quoteIn * tokensOut) revert SlippageExceeded(tokensOut, minTokensOut);
    }

    // ------------------------------------------------------------------ sell

    /// @notice Sells exactly `tokensIn` of `token` to its Pons curve. The caller approves this contract for
    ///         `tokensIn`, no more. The fee comes off the ETH the curve pays; the rest goes to `recipient`.
    /// @param minEthOut Least ETH `recipient` must receive, after the fee.
    /// @return ethOut ETH sent to `recipient`.
    function sell(address curve, address token, uint256 tokensIn, uint256 minEthOut, address recipient, uint256 deadline)
        external
        nonReentrant
        returns (uint256 ethOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (curve == address(0) || token == address(0) || recipient == address(0)) revert ZeroAddress();
        if (recipient == address(this)) revert BadRecipient();
        if (tokensIn == 0 || minEthOut == 0) revert ZeroAmount();
        (uint256 bps, bool pro) = feeBpsOf(msg.sender);

        uint256 gross = _sellToCurve(curve, IERC20(token), tokensIn, minEthOut);
        uint256 fee = (gross * bps) / BPS;
        ethOut = gross - fee;
        if (ethOut < minEthOut) revert SlippageExceeded(ethOut, minEthOut);

        // forge-lint: disable-next-line(reentrancy-events)
        emit Sold(msg.sender, token, recipient, curve, tokensIn, ethOut, fee, pro);
        _send(treasury, fee);
        _send(recipient, ethOut);
    }

    /// @dev Pulls exactly `tokensIn` from the caller, hands exactly that to the curve and returns the ETH the curve
    ///      paid, measured from this contract's balance.
    function _sellToCurve(address curve, IERC20 coin, uint256 tokensIn, uint256 minEthOut) internal returns (uint256 gross) {
        uint256 held = coin.balanceOf(address(this));
        coin.safeTransferFrom(msg.sender, address(this), tokensIn);
        uint256 received = coin.balanceOf(address(this)) - held;
        if (received != tokensIn) revert InexactPull(received, tokensIn);

        uint256 ethBefore = address(this).balance;
        coin.forceApprove(curve, tokensIn);
        // The return value is not used: the ETH is measured below.
        // slither-disable-next-line unused-return
        // forge-lint: disable-next-line(unused-return)
        IPonsCurve(curve).sell(tokensIn, minEthOut, address(this));
        // Nothing is left for the curve to pull later, whatever it took.
        if (coin.allowance(address(this), curve) != 0) coin.forceApprove(curve, 0);
        // A curve that took less than it was given would leave the seller's coins here: refuse the trade.
        uint256 left = coin.balanceOf(address(this));
        if (left != held) revert InexactPull(tokensIn - (left - held), tokensIn);

        gross = address(this).balance - ethBefore;
    }

    // ------------------------------------------------------------------ strays

    /// @notice Sends ETH that reached this contract outside a trade (a force-send) to the treasury. Open to anyone;
    ///         it cannot run during a trade, and outside one this contract holds nobody's funds.
    function sweep() external nonReentrant {
        uint256 amount = address(this).balance;
        emit Swept(address(0), amount);
        _send(treasury, amount);
    }

    /// @notice Sends a token balance that was transferred here by mistake to the treasury. Same rule as `sweep`.
    function sweepToken(address token) external nonReentrant {
        uint256 amount = IERC20(token).balanceOf(address(this));
        emit Swept(token, amount);
        if (amount != 0) IERC20(token).safeTransfer(treasury, amount);
    }

    /// @dev ETH arrives only from a curve during a trade (a sell's proceeds, a buy's refund).
    receive() external payable {
        if (!_reentrancyGuardEntered()) revert NotInTrade();
    }

    // ------------------------------------------------------------------ internal

    /// @dev A low-level read: a Pass contract that reverts, returns nothing or has no code reads as "not Pro".
    function _isPro(address account) internal view returns (bool) {
        (bool ok, bytes memory ret) = address(pass).staticcall(abi.encodeCall(IWeepholePass.isPro, (account)));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }

    /// @dev `to` is the treasury, the caller or the recipient the caller named, and `amount` is that trade's own ETH.
    function _send(address to, uint256 amount) internal {
        if (amount == 0) return;
        // forge-lint: disable-next-line(arbitrary-send-eth)
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
