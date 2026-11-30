// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {WeepholePass} from "../../src/WeepholePass.sol";

/// @notice Receiver that rejects every ETH transfer.
contract Rejector {
    receive() external payable {
        revert("no");
    }
}

/// @notice Payer or treasury that tries to buy again (or sweep) when it receives ETH.
contract Reenterer {
    WeepholePass public pass;
    address public victim;
    uint8 public mode; // 1 = buy for self, 2 = buy for victim, 3 = sweep
    bool public reentered;
    bool public reentrySucceeded;

    function setup(WeepholePass pass_, address victim_, uint8 mode_) external {
        pass = pass_;
        victim = victim_;
        mode = mode_;
    }

    function buyFor(address beneficiary, uint8 periods, uint256 maxWei) external payable {
        pass.buy{value: msg.value}(beneficiary, periods, maxWei);
    }

    receive() external payable {
        if (address(pass) == address(0) || reentered) return;
        reentered = true;
        bool ok;
        if (mode == 1) {
            (ok,) = address(pass).call{value: msg.value}(
                abi.encodeCall(WeepholePass.buy, (address(this), 1, type(uint256).max))
            );
        } else if (mode == 2) {
            (ok,) = address(pass).call{value: msg.value}(
                abi.encodeCall(WeepholePass.buy, (victim, 1, type(uint256).max))
            );
        } else if (mode == 3) {
            (ok,) = address(pass).call(abi.encodeCall(WeepholePass.sweep, ()));
        }
        reentrySucceeded = ok;
        if (!ok) revert("reentry refused");
    }
}
