// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.0;

import {TargetFunctions} from "./TargetFunctions.sol";

import {Test} from "forge-std/Test.sol";

import {FoundryAsserts} from "@chimera/FoundryAsserts.sol";

// forge test --match-contract CryticToFoundry -vv
contract CryticToFoundry is Test, TargetFunctions, FoundryAsserts {
    function setUp() public {
        setup();
    }

    // forge test --match-test test_crytic -vvv
    function test_crytic() public {}

    /// @dev Replays a sequence whose final handler call is expected to hit a tolerated failure. Such a handler
    ///      ends in a bare `require(false)` so the fuzzer can shrink it, which reverts with empty data, whereas a
    ///      property firing reverts with the assertion payload. Asserting the body is empty is therefore what pins
    ///      the tolerance; `vm.expectRevert` would accept either.
    function _expectToleratedFailure(bytes memory call) internal {
        (bool ok, bytes memory ret) = address(this).call(call);
        assertFalse(ok, "handler was expected to revert");
        assertEq(ret.length, 0, "a property fired instead of the handler's shrink revert");
    }

    /// @dev Replays a sequence ending in a `statelessTest` property, which reverts with a sentinel *after* its
    ///      assertions pass. Success is therefore not what a green property looks like from the outside, and the
    ///      sentinel is what distinguishes it both from a firing assertion and from an unmet precondition.
    function _expectStatelessPass(bytes memory call) internal {
        (bool ok, bytes memory ret) = address(this).call(call);
        assertFalse(ok, "stateless property was expected to revert with its sentinel");
        assertEq(ret, abi.encodeWithSignature("Error(string)", "statelessTest"), "stateless property did not pass");
    }

    /// === Recon Run 2026-11-09 post-v3.3 merge (3M calls, 3/228 broken) === ///

    // NOTE: Acknowledged - trusted-manager asset offramp, reservation variant (the manager releases the
    // AsyncRequestManager's REASON_DEPOSIT reservation behind a pending deposit); the cancel claim reverts
    // InsufficientReserve, verified 2026-11-09
    // forge test --match-test test_doomsday_claimCancelDeposit_1794220933 -vvvv
    // function test_doomsday_claimCancelDeposit_1794220933() public {
    //     shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
    //     shortcut_deposit_and_notify(0, 0, 1, 0, 0);
    //     balanceSheet_withdrawReserved(0, 1);
    //     vault_cancelDepositRequest();
    //     _expectStatelessPass(abi.encodeCall(this.doomsday_claimCancelDepositRequest_always_claimable, ()));
    // }

    // NOTE: Acknowledged - Issue #9 redeem variant (direct balanceSheet_issue strands an async redeem claim);
    // fails with "reverts on redeem for approved amount", verified 2026-11-09
    // forge test --match-test test_vault_maxRedeem_76245997 -vvvv
    // Reproducer: echidna/reproducers/7624599792990877199.txt
    // function test_vault_maxRedeem_76245997() public {
    //     shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
    //     shortcut_deposit_and_notify(0, 53984361892255660711, 1, 0, 361364801094123296224495795561385764766216516220522);
    //     balanceSheet_issue(28);
    //     shortcut_withdraw_and_claim_clamped(
    //         93492937513520573415757243395618262023, 0, 44651235000526507520143387666692450266937043674126968109
    //     );
    //     vault_maxRedeem(0, 0, 67905400972155734013727931269060449);
    // }

    // NOTE: Acknowledged - Issue #9 (direct balanceSheet_issue strands the withdraw); fails with
    // "Async vault withdraw failed for unknown reason", verified 2026-11-09
    // forge test --match-test test_vault_maxWithdraw_58384070 -vvvv
    // Reproducer: echidna/reproducers/583840706198938392.txt
    // function test_vault_maxWithdraw_58384070() public {
    //     shortcut_deployNewTokenPoolAndShare(0, 8655672856221723283816939891291811771599, false, false, false, false);
    //     restrictedTransfers_updateMemberBasic(1532700870);
    //     spoke_deployAndLinkVault(true);
    //     balanceSheet_issue(4582);
    //     shortcut_queue_redemption(1250, 0, 1473148108480945201999260092763134000239473);
    //     hub_notifyRedeem_clamped(1);
    //     vault_maxWithdraw(0, 0, 0);
    // }

    /// === Echidna Run 2026-11-01 corpus-seeded (4,186,117 calls of 10M, interrupted; 2/217 broken) === ///

    // NOTE: Acknowledged - Issue #9 (direct balanceSheet_issue strands the withdraw); fails with
    // "Async vault withdraw failed for unknown reason", verified 2026-11-01
    // forge test --match-test test_vault_maxWithdraw_84228442 -vvvv
    // Reproducer: echidna/reproducers/8422844252053244451.txt
    // function test_vault_maxWithdraw_84228442() public {
    //     shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
    //     restrictedTransfers_updateMemberBasic(1525451070);
    //     balanceSheet_issue(1);
    //     shortcut_withdraw_and_claim_clamped(45130336113315348865703075711717127093326146813627, 1009097346112611370, 0);
    //     vault_maxWithdraw(0, 0, 0);
    // }

    // NOTE: Acknowledged - Issue #9 redeem variant (direct balanceSheet_issue strands an async redeem claim);
    // fails with "reverts on redeem for approved amount", verified 2026-11-01
    // forge test --match-test test_vault_maxRedeem_88753985 -vvvv
    // Reproducer: echidna/reproducers/8875398512054627994.txt
    // function test_vault_maxRedeem_88753985() public {
    //     shortcut_deployNewTokenPoolAndShare(0, 0, false, false, false, false);
    //     shortcut_deposit_sync(0, 0);
    //     balanceSheet_issue(440712935703472194119973);
    //     spoke_deployAndLinkVault(true);
    //     shortcut_deposit_and_notify(
    //         90079101,
    //         8481833448882946820326532418899778,
    //         2806722302777432753113439153753,
    //         85129089542553082137466335612,
    //         2176804855356856522540901108183196
    //     );
    //     shortcut_redeem_and_notify(440436709120540403682381, 743403748684141002, 0);
    //     vault_maxRedeem(0, 0, 2);
    // }

    /// === Echidna Run 2026-08-12 fresh corpus (200,000,815 calls of 200M, COMPLETE; 4/221 broken) === ///

    // NOTE: Acknowledged - Issue #9 (direct balanceSheet_issue strands the withdraw); fails with
    // "Async vault withdraw failed for unknown reason", verified 2026-11-09
    // forge test --match-test test_vault_maxWithdraw_85120023 -vvvv
    // Reproducer: echidna/reproducers/8512002319267213205.txt
    // function test_vault_maxWithdraw_85120023() public {
    //     shortcut_deployNewTokenPoolAndShare(
    //         0x0, 0x8dc41e198afb60aa9d72369a598b2c3f906d22f28635e, false, false, false, false
    //     );
    //     restrictedTransfers_updateMemberBasic(0x5bb4e372);
    //     spoke_deployAndLinkVault(true);
    //     balanceSheet_issue(0x98bb68abcf17132);
    //     shortcut_queue_redemption(0x7e7, 0x0, 0x25956cb549bd2b0c42b8c7c84acd84b5b0feceba92efae3);
    //     hub_notifyRedeem_clamped(0x1);
    //     vault_maxWithdraw(0x0, 0x0, 0x0);
    // }

    // NOTE: Acknowledged - Issue #9 redeem variant (direct balanceSheet_issue strands an async redeem claim);
    // fails with "reverts on redeem for approved amount", verified 2026-11-09
    // forge test --match-test test_vault_maxRedeem_10496820 -vvvv
    // Reproducer: echidna/reproducers/10496820956295329423.txt
    // function test_vault_maxRedeem_10496820() public {
    //     shortcut_deployNewTokenPoolAndShare(0x0, 0x0, false, false, true, false);
    //     shortcut_deposit_and_notify(
    //         0x0, 0x2ed2efb1e9e087aa7, 0x1, 0x0, 0xcb8296959f828c68f787165ac55a9cfaa4b1b63ccef0f9
    //     );
    //     balanceSheet_issue(0x1d);
    //     shortcut_withdraw_and_claim_clamped(
    //         0x6c65a51d5bd0664d58a2c0cb4443e186c6, 0x0, 0x2bec5538b7ee368f50fdf37228be1cb027f6c80c5af01256f3
    //     );
    //     vault_maxRedeem(0x0, 0x0, 0x5c3d2e9099204b453fecadd26b90915f);
    // }

    // forge test --match-test test_doomsday_claimCancelDeposit_38720711 -vvvv
    // Reproducer: echidna/reproducers/3872071145002188583.txt
    function test_doomsday_claimCancelDeposit_38720711() public {
        shortcut_deployNewTokenPoolAndShare(0x0, 0x0, false, false, true, false);
        shortcut_deposit_and_cancel(0x0, 0x0, 0x4816cef6a7f15a122a53, 0x0, 0x0);
        hub_setPriceNonZero_clamped(0x0);
        hub_notifySharePrice_clamped();
        _expectStatelessPass(abi.encodeCall(this.doomsday_claimCancelDepositRequest_always_claimable, ()));
    }

    // forge test --match-test test_property_price_on_redeem_15617630 -vvvv
    // Reproducer: echidna/reproducers/15617630841664478108.txt
    function test_property_price_on_redeem_15617630() public {
        shortcut_deployNewTokenPoolAndShare(
            0x0, 0x00000000000000000000000002fac88b2474e273820580185dece08b87cbecc8, false, false, false, false
        );
        shortcut_deposit_sync(0x3, 0x96506ae517293);
        shortcut_withdraw_and_claim_clamped(
            0x10d0730def4d1b99d35f50440a6171a6cb02ec37f99d87265b6a11,
            0x1a8c9bac944166bc65e0,
            0x11a2c3d622a07ed528078976c3931c3a8bdb864eb30179c841b6f5
        );
        vault_cancelRedeemRequest();
        vault_requestRedeem_clamped(
            0x13bf3f81b63c97ae75d555f100e4b66750b009d7b5059, 0x7d02768bbc655960bccc457077ae6d20e34bc54050ba0
        );
        property_price_on_redeem();
    }

    /// === Echidna Run 2026-08-11 fresh corpus (95M calls of 200M, interrupted; 6/221 broken) === ///

    // forge test --match-test test_vault_mint_11816531 -vvvv
    // Reproducer: echidna/reproducers/1181653194437443030.txt
    function test_vault_mint_11816531() public {
        shortcut_deployNewTokenPoolAndShare(
            0x0, 0x19f407e2920018f836fdeecc5df454d61481c4c650d8a65da487526dd0300, false, false, false, false
        );
        hub_notifyAssetPrice();
        spoke_updateMember(0x452e98c42e4a77);
        hub_updateSharePrice(0xd2dc81, 0x11f1beba30e8c675054cb93880d, 0x51);
        hub_notifySharePrice_clamped();
        vault_mint(0xfb);
    }

    // forge test --match-test test_shortcut_mint_sync_67954625 -vvvv
    // Reproducer: echidna/reproducers/6795462559986210991.txt
    function test_shortcut_mint_sync_67954625() public {
        shortcut_deployNewTokenPoolAndShare(
            0x0, 0xa083cbf33ba8bdd4b1344e4e8b75fe5d4d21247c723979e6cfb75e4e484d1a8, true, true, false, true
        );
        shortcut_mint_sync(0x1f4, 0x800000000000000000);
    }

    // forge test --match-test test_doomsday_claimCancelDepositRequest_38406794 -vvvv
    // Reproducer: echidna/reproducers/3840679448969267043.txt
    function test_doomsday_claimCancelDepositRequest_38406794() public {
        shortcut_deployNewTokenPoolAndShare(
            0xb3, 0x18452f217acf34d2ccbd0e395ac987bc91a1137475a2867308ff6b23f6edf6a5, true, true, true, false
        );
        shortcut_deposit_and_notify(
            0xcf820560eccbf2c5,
            0x1f31e8b5e14,
            0x1607fca857bf4054460623df8b6d9306b6a0d6dfa9b161aa7f93013a3a7f9945,
            0x10000000000000000000000000002,
            0x3d2
        );
        add_new_asset(0x0);
        vault_cancelDepositRequest();
        spoke_registerAsset_clamped();
        // The run set this price raw at 0x3d33 (1.5e-14 in D18), far below PRICE_BAND_MIN, which overflowed uint128
        // inside the claim conversion. The handler is now internal and only the banded variant is fuzzable.
        spoke_updatePricePoolPerShare_clamped(0x3d33, 0x8bfca0e1a8fd08eb);
        _expectStatelessPass(abi.encodeCall(this.doomsday_claimCancelDepositRequest_always_claimable, ()));
    }

    // forge test --match-test test_hub_notifyDeposit_clamped_90747009 -vvvv
    // Reproducer: echidna/reproducers/9074700974290574948.txt
    function test_hub_notifyDeposit_clamped_90747009() public {
        shortcut_deployNewTokenPoolAndShare(
            0xff, 0xce6cef30f43f7eb6d80e6dbf163fde81b31bab76119a55da7b9a6623ebf3c920, true, true, true, false
        );
        shortcut_deposit_cancel_claim(
            0x3fdda299bc2e377d,
            0x5c8d749155717769e9bc81a,
            0x212c54360074a5b5b396c30af219c891355b0b9d80e762d869710518e60066e3,
            0x671ebabb6c1ce408c6bfaeebd492da29,
            0x2575c29c0269726f35d8fbc8110b17cd8cfda3c6bff9c94d18c894a2fc62b7d1
        );
        vault_requestDeposit_clamped(
            0x7d45e15715095ce8d835d0a81698a6b5869d3ad873857fd36cff503e19ed267b,
            0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffc
        );
        shortcut_approve_and_issue_shares(0x16, 0x1, 0x3fbf7e2e94f1b028e735a59617580f7b);
        hub_approveDeposits(0x2, 0x1b8eff9b770dd7d194);
        hub_forceCancelDepositRequest();
        hub_notifyDeposit_clamped(0x9049a017);
    }

    /// === Potential Issues === ///

    /// === Echidna Run 2026-08-04 corpus-seeded (133M calls, 11/223 broken; 4 new) === ///

    // forge test --match-test test_property_sum_of_possible_account_balances_leq_escrow_55350515 -vvvv
    // Reproducer: echidna/reproducers/5535051591071289340.txt
    function test_property_sum_of_possible_account_balances_leq_escrow_55350515() public {
        shortcut_deployNewTokenPoolAndShare(
            0x35, 0x16aa24e1f049048c968921eb82c29bc9b512d7a2b76513371ce891544a9730ad, false, false, false, false
        );
        spoke_deployAndLinkVault_clamped();
        shortcut_request_deposit(
            0x31,
            0x985d76f1a2014b8da484c44f7943,
            0xc86890edda2ae832689e517dcbe47c538d2a8bad553073aaead919261b5f8f3e,
            0xb2aba5fd81e2bde672f17587523a65f736cc5d8437c56132e6b0cec567817936
        );
        spoke_updatePricePoolPerShare(0x164b09454ca600e6dcd7389b20d79afd, uint64(block.timestamp));
        shortcut_approve_and_issue_shares(0x2e8, 0x1, 0x3217d4733aa90e9277fbd26898dd1d09);
        balanceSheet_issue(0x26cb0662e0af2a617505d2501f9b782);
        balanceSheet_withdrawShares_clamped(0xd042f8490246496aeb947ad5610893a);
        hub_notifyDeposit(0xa2ac1667);
        property_sum_of_possible_account_balances_leq_escrow();
    }

    // forge test --match-test test_vault_maxDeposit_12355366 -vvvv
    // Reproducer: echidna/reproducers/12355366416716022801.txt
    function test_vault_maxDeposit_12355366() public {
        shortcut_deployNewTokenPoolAndShare(
            0x37, 0x4eb122cc20abb2cdba4e7b37f653be6027f1cc2866ef482d22fe7887267d70f2, false, false, false, true
        );
        spoke_deployAndLinkVault_clamped();
        shortcut_request_deposit(
            0x1fc,
            0x10000000000000000000000000001,
            0xc86890edda2ae832689e517dcbe47c538d2a8bad553073aaead919261b5f8f3e,
            0xb2aba5fd81e2bde672f17587523a65f736cc5d8437c56132e6b0cec567817936
        );
        spoke_updatePricePoolPerShare(0x1da9251d3059f7b9d687f45f7719034c, uint64(block.timestamp));
        shortcut_approve_and_issue_shares(0x2e8, 0x1, 0x71686b8b513880fd89808e74d7544ed2);
        balanceSheet_issue(0x2712e26b70cab742de50ff02c40e724);
        balanceSheet_withdrawShares_clamped(0xa00fba5423aa5174ea9b8a56d00506f1);
        hub_notifyDeposit(0xfffffffc);
        _expectStatelessPass(
            abi.encodeCall(
                this.vault_maxDeposit,
                (0xead4f0fd63cf5c3f, 0x3, 0xd8859b681e3cec9c99f3eac4fc02e731bd86d594ec23ee6d71d3d3518afbb5a0)
            )
        );
    }

    // forge test --match-test test_hub_notifyDeposit_clamped_14558464 -vvvv
    // Reproducer: echidna/reproducers/14558464472902276330.txt
    function test_hub_notifyDeposit_clamped_14558464() public {
        shortcut_deployNewTokenPoolAndShare(
            0x37, 0x4eb122cc20abb2cdba4e7b37f653be6027f1cc2866ef482d22fe7887267d70f2, false, false, false, false
        );
        spoke_deployAndLinkVault_clamped();
        shortcut_request_deposit(
            0x1a1,
            0x10000000000000000000000000001,
            0xb6a689d5517c03f6507ec0f78c29e85b62cf064b3f507799989adc8d8d766419,
            0xb2aba5fd81e2bde672f17587523a65f736cc5d8437c56132e6b0cec567817936
        );
        shortcut_approve_and_issue_shares(0x230, 0x1, 0x66d702e51a22cd9b3e40fc9a8967485f);
        hub_approveDeposits(0x2, 0x9);
        hub_notifyDeposit_clamped(0x78e35de5);
    }

    // forge test --match-test test_hub_notifyDeposit_86456929 -vvvv
    // Reproducer: echidna/reproducers/8645692975431912158.txt
    function test_hub_notifyDeposit_86456929() public {
        shortcut_deployNewTokenPoolAndShare(
            0x37, 0x4eb122cc20abb2cdba4e7b37f653be6027f1cc2866ef482d22fe7887267d70f2, false, false, false, true
        );
        spoke_deployAndLinkVault_clamped();
        shortcut_request_deposit(
            0x1fc,
            0x10000000000000000000000000001,
            0xc86890edda2ae832689e517dcbe47c538d2a8bad553073aaead919261b5f8f3e,
            0xb2aba5fd81e2bde672f17587523a65f736cc5d8437c56132e6b0cec567817936
        );
        shortcut_approve_and_issue_shares(0x2e8, 0x1, 0x71686b8b513880fd89808e74d7544ed2);
        hub_approveDeposits(0x2, 0xf1);
        hub_notifyDeposit(0x1);
    }

    /// === Echidna Run 2026-08-05 fresh corpus (181M calls, 16/223 broken) === ///

    // NOTE: Acknowledged - Issue #9 redeem variant (direct balanceSheet_issue strands an async redeem claim);
    // fails with "reverts on redeem for approved amount", verified 2026-11-09
    // forge test --match-test test_vault_maxRedeem_16214614 -vvvv
    // Reproducer: echidna/reproducers/16214614930673504798.txt
    // function test_vault_maxRedeem_16214614() public {
    //     shortcut_deployNewTokenPoolAndShare(
    //         0x97, 0x6ade1e6e95ab9000d5dec78550891d77962ae98f119db15163d943a63dab3f27, false, false, false, true
    //     );
    //     spoke_deployAndLinkVault(true);
    //     shortcut_deposit_queue_cancel(
    //         0x8e3542c102ecf9e5,
    //         0x38d916db3f8d772695,
    //         0x270,
    //         0x1c6,
    //         0x3e4b346cc5f497ac1a8,
    //         0xdcc42c5a2550baf43fad41cc69544756b11143d2eda7386f6c550e8dc1e21604
    //     );
    //     balanceSheet_issue(0x10000000000000000000000000001);
    //     shortcut_cancel_redeem_immediately_issue_and_revoke_clamped(
    //         0x398fa63f341d48a9626d94434425ed4d404864230cfab2f55eb2bda40bb97cbe, 0x10000000000000000000000000001, 0x195
    //     );
    //     hub_notifyRedeem_clamped(0xac919006);
    //     vault_maxRedeem(0x107f66f08dbcb, 0x1fc, 0x33465828e2925a6c2d7c1cbcb4cf12d8b760e4631920f7bf0ef0642a80d18fee);
    // }

    // forge test --match-test test_property_availableGtQueued_58576534 -vvvv
    // Reproducer: echidna/reproducers/5857653413569002903.txt
    function test_property_availableGtQueued_58576534() public {
        shortcut_deployNewTokenPoolAndShare(0xe, 0x4, false, false, false, false);
        balanceSheet_overReserve_clamped(0xc16b60e4d36003b5b4f33fd464f);
        balanceSheet_submitQueuedAssets(0x3aa9c59cc2014d7a01903c60392ef);
        balanceSheet_unreserve_clamped(0x96f455321f4917e56b1608f207f3f1);
        property_availableGtQueued();
    }

    // NOTE: Acknowledged - Issue #9 (direct balanceSheet_issue strands the withdraw); fails with
    // "Async vault withdraw failed for unknown reason", verified 2026-11-09
    // forge test --match-test test_vault_maxWithdraw_60367028 -vvvv
    // Reproducer: echidna/reproducers/6036702894616892040.txt
    // function test_vault_maxWithdraw_60367028() public {
    //     shortcut_deployNewTokenPoolAndShare(
    //         0x97, 0x6ade1e6e95ab9000d5dec78550891d77962ae98f119db15163d943a63dab3f27, false, false, false, true
    //     );
    //     spoke_deployAndLinkVault(true);
    //     shortcut_deposit_queue_cancel(
    //         0x8e3542c102ecf9e5,
    //         0x38d916db3f8d772695,
    //         0x270,
    //         0x1c6,
    //         0x3e4b346cc5f497ac1a8,
    //         0xdcc42c5a2550baf43fad41cc69544756b11143d2eda7386f6c550e8dc1e21604
    //     );
    //     balanceSheet_issue(0x10000000000000000000000000001);
    //     shortcut_cancel_redeem_immediately_issue_and_revoke_clamped(
    //         0x398fa63f341d48a9626d94434425ed4d404864230cfab2f55eb2bda40bb97cbe, 0x10000000000000000000000000001, 0x195
    //     );
    //     hub_notifyRedeem_clamped(0xb7ef87c8);
    //     hub_notifyDeposit_clamped(0xa77303f5);
    //     vault_maxWithdraw(0xe0dfa42d3c162b86, 0x1ca, 0xacd791c6c280c3cca126aac6906d368d68f762580aecf3b5e4411c19bc188449);
    // }

    // forge test --match-test test_doomsday_claimCancelDepositRequest_always_claimable_10850674 -vvvv
    // Reproducer: echidna/reproducers/10850674109114713334.txt
    function test_doomsday_claimCancelDepositRequest_always_claimable_10850674() public {
        shortcut_deployNewTokenPoolAndShare(
            0xb, 0xe88476592b04562e7a68f1e59d6add1196503d3af55f843e1ef50f8c47622d0, false, false, false, false
        );
        spoke_deployAndLinkVault(true);
        shortcut_deposit_and_cancel(
            0x6c,
            0x146b3c4fe52773e3ec223953df804a7a,
            0xa34037d451680dcc745cd7715f80cbbaed6bd116cc5,
            0x5f75db428881b70b0507e39fe5ca259,
            0x3c7ee826444f72c395812c65ad10629ed729324edbba024612d0786f336b592d
        );
        hub_setPriceNonZero_clamped(0x0);
        hub_notifySharePrice_clamped();
        _expectStatelessPass(abi.encodeCall(this.doomsday_claimCancelDepositRequest_always_claimable, ()));
    }

    // forge test --match-test test_property_price_on_redeem_99820132 -vvvv
    // Reproducer: echidna/reproducers/998201328162819702.txt
    function test_property_price_on_redeem_99820132() public {
        shortcut_deployNewTokenPoolAndShare(
            0x7e, 0x68e719e409b84fa82fa6ab26b3b9f7b441192adb802f72573fe51ffe72fb467d, false, false, false, false
        );
        shortcut_deposit_sync(0x3, 0x1507933d79bf8e082d738d011e9c);
        vault_deposit_clamped(0x3eb);
        shortcut_redeem_and_claim(
            0xf8, 0xfffffffffffffffffffffffffffffffb, 0xc7caf29527f06aeb0fb16909d848a18ca6f71bf37f0bcd4c86e4dcb547ed08d2
        );
        shortcut_cancel_redeem_clamped(
            0x7874aeb207f8eb00b9c337f3cef2947b3027a34a52b44aaf8ea1cdae694b38,
            0x58e6815f365c8ca9e89f95fcca0e2597,
            0x4d2ab8f8fd92f6839e139dba2ad1e89528402d3a973a793bc9559a2a64bab78d
        );
        shortcut_cancel_redeem_immediately_issue_and_revoke_clamped(
            0x757309499e8951018f0eaa8cba378206bfc34a292640b5e4af4cb309a001cc82,
            0x464e3f9dbb1cc9bd1a594ae03c4bf7e9,
            0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
        );
        property_price_on_redeem();
    }

    // forge test --match-test test_shortcut_queue_deposit_15559228 -vvvv
    // Reproducer: echidna/reproducers/15559228300473677378.txt
    function test_shortcut_queue_deposit_15559228() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x3918de79005b1a55f554e002808d3bc4b718c39fb73d7fb1c72f98b22044bf5b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x1fa);
        balanceSheet_overReserve_clamped(0x10000000000000000000000000002);
        balanceSheet_unreserve_clamped(0x10000000000000000000000000001);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_queue_deposit,
                (
                    0x52655bd7b4bdf1,
                    0x5a9fc3bcf13af807577e8e30212f52d,
                    0xa88c4242fa0576efc67d419fbb66aa614fd85900aee8c89ea6d27ee2fc19ac7,
                    0x10000000000000000000000000001,
                    0xe5bd2b3cf15961a75e1d71cc8c7824cedffd942fd9ecfdb03073097e2343a32b,
                    0x538c8a4417fa8735ccd54d9a5d6cacac
                )
            )
        );
    }

    // forge test --match-test test_shortcut_deposit_queue_cancel_17109970 -vvvv
    // Reproducer: echidna/reproducers/17109970271358187559.txt
    function test_shortcut_deposit_queue_cancel_17109970() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, false, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x213a348e0dac459c90e6f60613cd20b90c41c7e0e82ef2e1f9ec8b070ec760b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x16b);
        balanceSheet_overReserve_clamped(0x39e7157199851240f57af9b4cb49);
        balanceSheet_unreserve_clamped(0xb085f4226cf846e5772f8470a41c);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_deposit_queue_cancel,
                (
                    0x4a9d91ddbb66d436,
                    0x631bfdf6557d28ca3da1ee2d8aa1f103,
                    0xf356cb93700db9f92e25e9b5f3a06739d5f3d66d4841418c9ca78991afaa3138,
                    0x7ceddf855d31b6094f7366b0f067351f,
                    0x37b41decc9751252009818515d91ab2b,
                    0x259
                )
            )
        );
    }

    // forge test --match-test test_shortcut_deposit_cancel_claim_10266316 -vvvv
    // Reproducer: echidna/reproducers/1026631671465223453.txt
    function test_shortcut_deposit_cancel_claim_10266316() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x3918de79005b1a55f554e002808d3bc4b718c39fb73d7fb1c72f98b22044bf5b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x1fa);
        balanceSheet_overReserve_clamped(0x10000000000000000000000000002);
        balanceSheet_unreserve_clamped(0x10000000000000000000000000002);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_deposit_cancel_claim,
                (
                    0x107f66f08dbbe,
                    0xdfdf9d323b5184a598827cf4016ad94,
                    0x1507d77009664c83bd9892dac8ef842b184ef9fe675108cdab730e11aa9c082a,
                    0x10000000000000000000000000002,
                    0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffa
                )
            )
        );
    }

    // forge test --match-test test_shortcut_deposit_and_cancel_27185417 -vvvv
    // Reproducer: echidna/reproducers/2718541782903821410.txt
    function test_shortcut_deposit_and_cancel_27185417() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x3918de79005b1a55f554e002808d3bc4b718c39fb73d7fb1c72f98b22044bf5b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x1fa);
        balanceSheet_overReserve_clamped(0x10000000000000000000000000002);
        balanceSheet_unreserve_clamped(0x10000000000000000000000000001);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_deposit_and_cancel,
                (
                    0x20ca720df5673f85,
                    0x87cb5c82f154088c45c7e198d04e2339,
                    0x192afc53defe2710d243ba1322fcf7af2c5d98d6107518aeb5017b8beb5850be,
                    0xc9ca4d34c9d0a7c8675c00334fb5a769,
                    0xef234deabefd5195bf27ade95a6617ea193722cf9c4d5d511c7d292189902b8a
                )
            )
        );
    }

    // forge test --match-test test_property_sum_of_possible_account_balances_leq_escrow_44426362 -vvvv
    // Reproducer: echidna/reproducers/4442636297686938057.txt
    function test_property_sum_of_possible_account_balances_leq_escrow_44426362() public {
        shortcut_deployNewTokenPoolAndShare(
            0x1, 0x7dc473d2bbf56fee16b50cfa3f72ff9ca1d0d354405c63a2115a9492449fbbe1, false, true, true, false
        );
        shortcut_deposit_queue_cancel(
            0x3c7,
            0x63d71335b2a70c4c19d930f4b1e42228,
            0xb71cc8756219f0ada2a3f02b10fa0620acd70d81e80851066a594e3b78d0276,
            0x1,
            0x236,
            0xc0cbc5731be2b154e839c9b803f4ba024e03db0486d48fb462c39c0d8a294ddd
        );
        balanceSheet_issue(0x1343054de0825f2d1ca06e9c3cca);
        balanceSheet_withdrawShares_clamped(0xc82e3a165f68bcfbb481fdd4ae47a7ac);
        hub_notifyDeposit(0x3c1);
        property_sum_of_possible_account_balances_leq_escrow();
    }

    // forge test --match-test test_shortcut_deposit_and_notify_15355228 -vvvv
    // Reproducer: echidna/reproducers/15355228665738510602.txt
    function test_shortcut_deposit_and_notify_15355228() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x3918de79005b1a55f554e002808d3bc4b718c39fb73d7fb1c72f98b22044bf5b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x1fa);
        balanceSheet_overReserve_clamped(0x10000000000000000000000000002);
        balanceSheet_unreserve_clamped(0x8501f07d42a707dc316cad4539625779);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_deposit_and_notify,
                (
                    0xf00bd4ff4d451d1f,
                    0x10000000000000000000000000002,
                    0x8e,
                    0xfffffffffffffffffffffffffffffffd,
                    0xcfead9baf2f310ea8bf3abf8ad62e91a2734bdd95eea6ca87826a6c0f7c3da58
                )
            )
        );
    }

    // forge test --match-test test_vault_maxDeposit_11125105 -vvvv
    // Reproducer: echidna/reproducers/1112510517873513172.txt
    function test_vault_maxDeposit_11125105() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        shortcut_deposit_queue_cancel(
            0x3c7,
            0xa59a30ef536ec93277b35edcfac58032,
            0xb71cc8756219f0ada2a3f02b10fa0620acd70d81e80851066a594e3b78d0276,
            0x1,
            0x236,
            0xc0cbc5731be2b154e839c9b803f4ba024e03db0486d48fb462c39c0d8a294ddd
        );
        balanceSheet_overReserve_clamped(0x10000000000000000000000000001);
        balanceSheet_issue(0x10000000000000000000000000003);
        balanceSheet_withdrawShares_clamped(0xfffffffffffffffffffffffffffffffc);
        shortcut_manager_withdraw_and_revoke(0x69fc5ad1784859fe0861bd1caaa727e1);
        hub_notifyDeposit(0xd7bc6133);
        shortcut_deposit_and_notify(
            0x48e64a34483c8a9,
            0x95fa306228ebb3fa970b3f988eec76dd,
            0x5235ef8acf91214fd99128f1c9728595,
            0x10000000000000000000000000001,
            0xe9928605cc23d7485e56684b0a34d9cc5de1c4d96bae953d8ef671af5facc7cd
        );
        _expectStatelessPass(
            abi.encodeCall(
                this.vault_maxDeposit,
                (0x5ce6a5c, 0x2a9697b7, 0x657a65df168d5c248ef053b07ebcd6b990aacbc69423b9d181f5d91ff6a797cf)
            )
        );
    }

    // forge test --match-test test_vault_maxMint_13511503 -vvvv
    // Reproducer: echidna/reproducers/13511503806108098033.txt
    function test_vault_maxMint_13511503() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        shortcut_deposit_queue_cancel(
            0x3c7,
            0xa59a30ef536ec93277b35edcfac58032,
            0xb71cc8756219f0ada2a3f02b10fa0620acd70d81e80851066a594e3b78d0276,
            0x1,
            0x236,
            0xc0cbc5731be2b154e839c9b803f4ba024e03db0486d48fb462c39c0d8a294ddd
        );
        balanceSheet_overReserve_clamped(0x10000000000000000000000000001);
        balanceSheet_issue(0x10000000000000000000000000003);
        balanceSheet_withdrawShares_clamped(0xfffffffffffffffffffffffffffffffc);
        shortcut_manager_withdraw_and_revoke(0x69fc5ad1784859fe0861bd1caaa727e1);
        hub_notifyDeposit(0xd7bc6133);
        shortcut_deposit_and_notify(
            0x48e64a34483c8a9,
            0x95fa306228ebb3fa970b3f988eec76dd,
            0x5235ef8acf91214fd99128f1c9728595,
            0x10000000000000000000000000001,
            0xe9928605cc23d7485e56684b0a34d9cc5de1c4d96bae953d8ef671af5facc7cd
        );
        _expectStatelessPass(
            abi.encodeCall(
                this.vault_maxMint,
                (0x107f66f08dbd3, 0xd9518068, 0x58db963e2ba133a28ff5681e476843245554757c93ed36f4dcb830a65d9b04d2)
            )
        );
    }

    // forge test --match-test test_shortcut_request_deposit_32131728 -vvvv
    // Reproducer: echidna/reproducers/3213172838932139285.txt
    function test_shortcut_request_deposit_32131728() public {
        shortcut_deployNewTokenPoolAndShare(
            0xd4, 0xd365b30aed8a71d067f9f3d269c57a6e78b0e8a2d40c15c03f371d95ce33f273, false, true, true, false
        );
        balanceSheet_noteDeposit(0x0, 0xfffffffffffffffffffffffffffffffc);
        switch_actor(0x3918de79005b1a55f554e002808d3bc4b718c39fb73d7fb1c72f98b22044bf5b);
        balanceSheet_withdraw(0x0, 0x10000000000000000000000000002);
        balanceSheet_submitQueuedAssets(0x1fa);
        balanceSheet_overReserve_clamped(0x10000000000000000000000000002);
        balanceSheet_unreserve_clamped(0x10000000000000000000000000002);
        _expectToleratedFailure(
            abi.encodeCall(
                this.shortcut_request_deposit,
                (
                    0x7795d1eca0688a97,
                    0x83e1f54f91610903dfe7ff5693c3b92,
                    0x2d6,
                    0x867ab866832339ca977d22c155621b437299e1015b19686ee5866d0368dfce92
                )
            )
        );
    }
}
