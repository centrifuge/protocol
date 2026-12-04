// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {FoundryHarness} from "./FoundryHarness.sol";

/// @dev Drives the rebate vault through the extreme-amount checks and through trades at a rebate past the trade, so a
///      setup change that leaves it out of either fails here.
contract RebateReachability is FoundryHarness {
    /// @dev Actor seed 3 is actor 0 with the bit that picks the rebate vault.
    function testRebate_extremeAmountsReachTheRebateVault() public {
        for (uint256 k; k < 24; k++) {
            vault_extremeAmounts(3, false, k * 12 + k % 12, k * 29 + 5);
        }
        assertGt(ok["vault_extremeAmounts"], 0, "unreachable: vault_extremeAmounts on the rebate vault");
        rebate_setRate(20_000);
        vault_extremeAmounts(3, false, 5 * 12 + 5, 7 * 12 + 2);
        _assertNoFailures();
    }

    /// @dev Redemptions at a rebate of 150%, each going through with its conservation checks or refused as the
    ///      specification allows. The handler's deposit is sized by `maxDeposit`, which offers nothing at such a rate.
    function testRebate_pastTheTrade() public {
        flow_deposit(0, 0, 1_000 * ONE_ASSET, 1);
        rebate_setRate(15_000);
        vault_rebatedTrade(0, 10 * ONE_SHARE, 1);
        vault_rebatedTrade(0, 20 * ONE_SHARE, 3);
        assertEq(
            ok["vault_rebatedTrade"] + ok["vault_rebatePastTrade"],
            2,
            "a redemption at a rebate past the trade was skipped or refused unexplained"
        );
        _assertNoFailures();
        assertProperties();
    }
}
