// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {FoundryHarness} from "./FoundryHarness.sol";

import {IVaultEvents} from "../../../src/vaults/interfaces/IAsyncVault.sol";

import {Vm} from "forge-std/Vm.sol";

/// @dev Drives the per-period vault, whose windows run under a notice, into the states only a notice reaches: several windows of a side open at once, a closed
///      one that only a keeper sends, and a gift kept out of the slots held for open windows.
contract NoticeWindowReachability is FoundryHarness {
    /// @dev Redemptions half an hour apart under a 90-minute notice, from just past a window's start, reach three windows
    ///      that are all still open; a later window does not send an earlier one, and the keeper sends each as it closes.
    function testNotice_severalWindowsOpenAtOnce() public {
        flow_deposit(0, 0, 2_000 * ONE_ASSET, 1);
        vm.warp((block.timestamp / PERIOD + 1) * PERIOD + 21 minutes);
        for (uint256 i; i < 4; i++) {
            vault_requestRedeem(0, 0, PER_PERIOD_VAULT, ONE_SHARE);
            if (i < 3) vm.warp(block.timestamp + 30 minutes);
        }
        uint256 flushed = ok["vault_flush"];
        keeper_flushNoticeWindows();
        assertEq(ghost_widestNotice, 3, "three windows of a side were not open at once");
        assertEq(ok["vault_flush"], flushed, "the keeper sent a window that was still open");

        vm.warp(block.timestamp + 30 minutes);
        keeper_flushNoticeWindows();
        assertEq(ok["vault_flush"], flushed + 1, "the keeper did not send the window that closed");
        assertGt(ok["keeper_flushNoticeWindows"], 1, "unreachable: keeper_flushNoticeWindows");
        _assertNoFailures();
        assertProperties();
    }

    /// @dev At the smallest horizon a controller's open windows keep all but one slot, so a deposit another account funds
    ///      for a controller with a window of its own stays outside the horizon until a keeper folds it.
    function testNotice_giftIsKeptOutOfOpenWindowSlots() public {
        vault_requestDeposit(0, 0, PER_PERIOD_VAULT, 100 * ONE_ASSET);
        vm.warp(block.timestamp + PERIOD);
        vm.recordLogs();
        vault_requestDeposit(1, 0, PER_PERIOD_VAULT, 100 * ONE_ASSET);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool refused;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(vaults[PER_PERIOD_VAULT])) continue;
            if (logs[i].topics[0] != IVaultEvents.OutsideHorizon.selector) continue;
            refused = refused || address(uint160(uint256(logs[i].topics[2]))) == actors[0];
        }
        Req memory gift = reqs[reqs.length - 1];
        assertEq(gift.vault, PER_PERIOD_VAULT, "the gift was not made");
        assertGt(
            vaults[PER_PERIOD_VAULT].contribution(uint96(gift.requestId), actors[0]).amount, 0, "the gift was not made"
        );
        assertTrue(refused, "a gift took a slot kept for open windows");
        _assertNoFailures();
        assertProperties();
    }
}
