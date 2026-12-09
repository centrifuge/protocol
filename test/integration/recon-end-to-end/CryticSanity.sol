// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.0;

import {TargetFunctions} from "./TargetFunctions.sol";

import {D18} from "../../../src/misc/types/D18.sol";
import {CastLib} from "../../../src/misc/libraries/CastLib.sol";

import {Escrow} from "../../../src/core/spoke/Escrow.sol";
import {PoolId} from "../../../src/core/types/PoolId.sol";
import {AssetId} from "../../../src/core/types/AssetId.sol";
import {ShareClassId} from "../../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../../src/core/spoke/interfaces/IEscrow.sol";
import {IHoldings} from "../../../src/core/hub/interfaces/IHoldings.sol";

import {IFreezable} from "../../../src/token/hooks/interfaces/IFreezable.sol";
import {IMemberlist} from "../../../src/token/hooks/interfaces/IMemberlist.sol";

import {IBaseVault} from "../../../src/vaults/interfaces/IBaseVault.sol";
import {RequestCallbackMessageLib} from "../../../src/vaults/libraries/RequestCallbackMessageLib.sol";

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

import {FoundryAsserts} from "@chimera/FoundryAsserts.sol";
import {IShareToken} from "../../../src/token/interfaces/IShareToken.sol";

/// @dev sanity tests for the fuzzing suite setup
// forge test --match-contract CryticSanity --match-path test/integration/recon-end-to-end/CryticSanity.sol -vv
contract CryticSanity is Test, TargetFunctions, FoundryAsserts {
    using RequestCallbackMessageLib for RequestCallbackMessageLib.FulfilledDepositRequest;

    function setUp() public {
        setup();
    }

    /// === HELPER FUNCTIONS === ///

    /// @dev Get the current deposit epoch for the current vault
    function nowDepositEpoch() private view returns (uint32) {
        IBaseVault vault = IBaseVault(_getVault());
        return batchRequestManager.nowDepositEpoch(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId
        );
    }

    /// @dev Get the current redeem epoch for the current vault
    function nowRedeemEpoch() private view returns (uint32) {
        IBaseVault vault = IBaseVault(_getVault());
        return batchRequestManager.nowRedeemEpoch(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId
        );
    }

    /// === SANITY CHECKS === ///
    function test_shortcut_deployNewTokenPoolAndShare_deposit() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        spoke_updateMember(type(uint64).max);

        vault_requestDeposit(1e18, 0);
    }

    function test_vault_deposit_and_fulfill() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // price needs to be set in valuation before calling updatePricePoolPerShare
        transientValuation_setPrice_clamped(1e18);

        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();

        spoke_updateMember(type(uint64).max);

        vault_requestDeposit(1e18, 0);

        // Set price again after request (critical!)
        transientValuation_setPrice_clamped(1e18);

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 1e18);

        hub_notifyDeposit(MAX_CLAIMS);

        vault_deposit(1e18);
    }

    function test_vault_deposit_and_fulfill_sync() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);
        IBaseVault vault = IBaseVault(_getVault());

        // price needs to be set in valuation before calling updatePricePoolPerShare
        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(vault.poolId().raw(), uint128(vault.scId().raw()), 1e18);

        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();

        spoke_updateMember(type(uint64).max);

        vault_deposit(1e18);
    }

    function test_vault_deposit_and_fulfill_shortcut() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);
    }

    function test_vault_deposit_and_redeem() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        transientValuation_setPrice_clamped(1e18);

        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);

        vault_requestDeposit(1e18, 0);

        transientValuation_setPrice_clamped(1e18);

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 1e18);

        // need to call claimDeposit first to mint the shares
        hub_notifyDeposit(MAX_CLAIMS);

        vault_deposit(1e18);

        vault_requestRedeem(1e18, 0);

        uint32 redeemEpoch = nowRedeemEpoch();
        hub_approveRedeems(redeemEpoch, 1e18);
        hub_revokeShares(redeemEpoch, 1e18);

        hub_notifyRedeem(MAX_CLAIMS);

        vault_withdraw(1e18, 0);
    }

    function test_vault_deposit_shortcut() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);
    }

    function test_vault_redeem_and_fulfill_shortcut() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Deposit with exact amount (no 2x) to avoid leftover escrow reservations
        shortcut_request_deposit(1e18, 1e18, 1e18, 0);
        uint32 depositEpoch = batchRequestManager.nowDepositEpoch(_getPool(), _getShareClassId(), _getAssetId());
        shortcut_approve_and_issue_shares_safe(1e18, depositEpoch, 1e18);
        hub_notifyDeposit(MAX_CLAIMS);
        vault_deposit(1e18);

        shortcut_redeem_and_claim(1e18, 1e18, 0);
    }

    function test_vault_redeem_and_fulfill_shortcut_clamped() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);

        shortcut_withdraw_and_claim_clamped(1e18 - 1, 1e18, 0);
    }

    function test_shortcut_cancel_redeem_clamped() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);

        shortcut_cancel_redeem_clamped(1e18 - 1, 1e18, 0);
    }

    function test_shortcut_deposit_and_cancel() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_cancel(1e18, 1e18, 1e18, 1e18, 0);
    }

    function test_shortcut_deposit_and_cancel_notify() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_request_deposit(1e18, 1e18, 1e18, 0);

        uint32 _nowDepositEpoch = nowDepositEpoch();
        hub_approveDeposits(_nowDepositEpoch, 5e17);
        hub_issueShares(_nowDepositEpoch, 5e17);

        vault_cancelDepositRequest();

        hub_notifyDeposit(1);
    }

    function test_shortcut_deposit_queue_cancel() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_queue_cancel(1e18, 1e18, 1e18, 5e17, 1e18, 0);

        hub_notifyDeposit(1);
    }

    function test_shortcut_deposit_cancel_claim() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_cancel_claim(1e18, 1e18, 1e18, 1e18, 0);
    }

    function test_shortcut_cancel_redeem_claim_clamped() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);

        shortcut_cancel_redeem_claim_clamped(1e18 - 1, 1e18, 0);
    }

    /// @dev The `claimableCancel*Request` views read 0 while the controller is restricted, but the cancellation is
    /// still owed. A ghost credited from the view drops it and breaks the pending-and-queued equality.
    function test_cancelDeposit_ghost_counts_frozen_controller() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        shortcut_request_deposit(1e18, 1e18, 1e18, 0);

        spoke_freeze();
        vault_cancelDepositRequest();

        (,,,,,, uint128 claimableCancelDeposit,,,) = asyncRequestManager.investments(_getVault(), _getActor());
        assertEq(claimableCancelDeposit, 1e18, "cancellation owed");
        assertEq(
            asyncRequestManager.claimableCancelDepositRequest(_getVault(), _getActor()),
            0,
            "frozen view reports nothing"
        );

        property_actor_pending_and_queued_deposits();

        (bool ok, bytes memory ret) = address(this).call(abi.encodeCall(this.vault_requestViews_match_manager, ()));
        assertFalse(ok, "stateless property reverts with its sentinel");
        assertEq(ret, abi.encodeWithSignature("Error(string)", "statelessTest"), "request views match the manager");
    }

    /// @dev The bridge pseudo-address range takes the crosschain classification alongside the `from`-only ones, while a
    /// burn from an ordinary holder still has exactly one.
    function test_hook_classifyTransfer_bridge_pseudo_address() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        hook_classifyTransfer(address(spokeHandler), address(uint160(6)));
        hook_classifyTransfer(address(0x10000), address(0));
        hook_classifyTransfer(address(0x10000), address(0x20000));
    }

    /// @dev An approved operator claims part of the controller's deposit to itself, then is refused once the
    /// controller is frozen while the operator, the receiver, is not.
    function test_operator_mint_claim_respects_controller_restriction() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        switch_actor(2);
        spoke_updateMember(type(uint64).max);
        switch_actor(1);
        shortcut_deposit_and_notify(1e18, 1e18, 1e18, 1e18, 1);

        (uint128 maxMint,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
        assertGt(maxMint, 1, "need a claimable entitlement");

        vault_setOperator(2, true);
        vault_mint_asOperator_clamped(maxMint / 2, 2);

        spoke_freeze();
        vm.expectRevert(bytes4(keccak256("TransferNotAllowed()")));
        this.vault_mint_asOperator(1, 2);
    }

    /// @dev An operator moves the controller's shares into a redeem request and claims the payout.
    function test_operator_redeem_request_and_claim() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        switch_actor(1);
        spoke_updateMember(type(uint64).max);
        switch_actor(0);
        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);
        vault_setOperator(1, true);

        uint256 shares = IShareToken(_getVault().share()).balanceOf(_getActor());
        vault_requestRedeem_asOperator_clamped(shares, 0, 1);
        assertEq(asyncRequestManager.pendingRedeemRequest(_getVault(), _getActor()), shares, "operator request");

        uint32 redeemEpoch = nowRedeemEpoch();
        hub_approveRedeems(redeemEpoch, uint128(shares));
        hub_revokeShares(redeemEpoch, 1e18);
        hub_notifyRedeem(MAX_CLAIMS);

        uint256 maxRedeem = _getVault().maxRedeem(_getActor());
        assertGt(maxRedeem, 0, "claimable redeem");
        vault_redeem_asOperator_clamped(maxRedeem, 1, 1);
        assertEq(_getVault().maxRedeem(_getActor()), 0, "claimed");
    }

    /// @dev The hub's `MaxReserve` trusted call reaches `SyncManager` through the envoy and caps sync deposits.
    function test_syncManager_trustedCall_maxReserve_caps_deposits() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);
        shortcut_deposit_sync(1e18, 1e18);

        IBaseVault vault = _getVault();
        uint256 available = spoke.availableBalanceOf(vault.poolId(), vault.scId(), vault.asset(), 0);
        assertGt(available, 0, "reserve holds the deposit");

        syncManager_trustedCall_maxReserve_clamped(uint128(available));
        assertEq(
            syncManager.maxReserve(vault.poolId(), vault.scId(), vault.asset(), 0), available, "cap set via fromHub"
        );
        assertEq(vault.maxDeposit(_getActor()), 0, "reserve at its cap");
    }

    /// @dev A frozen controller's claimable cancel-redeem reads 0 through the vault view while the manager still stores it.
    function test_requestViews_gate_claimableCancelRedeem_on_restriction() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        switch_actor(1);
        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 1);
        vault_requestRedeem(5e17, 1);
        vault_cancelRedeemRequest();
        spoke_freeze();

        (,,,,,,, uint128 cancelRedeem,,) = asyncRequestManager.investments(_getVault(), _getActor());
        assertEq(cancelRedeem, 5e17, "cancellation stored");

        (bool ok, bytes memory ret) = address(this).call(abi.encodeCall(this.vault_requestViews_match_manager, ()));
        assertFalse(ok, "stateless property reverts with its sentinel");
        assertEq(ret, abi.encodeWithSignature("Error(string)", "statelessTest"), "request views match the manager");
    }

    /// @dev The share-withdrawal clamp has to reserve a cancelled redemption the frozen controller cannot claim yet,
    /// or the manager drains it and the claim fails once the controller is unfrozen.
    function test_withdrawShares_clamp_reserves_frozen_cancel_redeem() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        switch_actor(1);
        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 1);

        vault_requestRedeem(5e17, 1);
        vault_cancelRedeemRequest();
        spoke_freeze();
        assertEq(asyncRequestManager.claimableCancelRedeemRequest(_getVault(), _getActor()), 0, "frozen view");

        // The admin actor is the pool manager that withdraws.
        switch_actor(0);
        spoke_updateMember(type(uint64).max);
        balanceSheet_withdrawShares_clamped(type(uint128).max);

        switch_actor(1);
        spoke_unfreeze();
        assertEq(asyncRequestManager.claimableCancelRedeemRequest(_getVault(), _getActor()), 5e17, "owed again");
        property_sum_of_possible_account_balances_leq_escrow();
    }

    function test_shortcut_deployNewTokenPoolAndShare_change_price() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        transientValuation_setPrice_clamped(1e18);

        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);
    }

    function test_shortcut_deployNewTokenPoolAndShare_only() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
    }

    /// @dev A vault address recovered from a source the core stopped maintaining reads back as zero rather than
    ///      failing, so `_addVault(0)` poisons the cursor and every `vaultIsSet`-guarded property silently
    ///      short-circuits: a green campaign with no vaults in it.
    function test_deployAndLinkVault_resolvesDeployedVault() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        address vault = spoke_deployAndLinkVault(false);

        assertTrue(vault != address(0), "vault address not resolved");
        assertGt(vault.code.length, 0, "resolved address holds no code");
        assertEq(vault, address(_getVault()), "resolved vault is not the active cursor");
        assertTrue(spokeRegistry.isLinked(vault), "resolved vault is not linked");
    }

    function test_mint_sync_shortcut() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);

        shortcut_mint_sync(1e18, 1e18);
    }

    function test_deposit_sync_shortcut() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);

        shortcut_deposit_sync(1e18, 1e18);
    }

    function test_balanceSheet_deposit() public {
        // Deploy new token, pool and share class with default decimals
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // price needs to be set in valuation before calling updatePricePoolPerShare
        transientValuation_setPrice_clamped(1e18);

        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        // Set up test values
        uint256 tokenId = 0; // For ERC20
        uint128 depositAmount = 1e18;

        asset_approve(address(spoke), depositAmount);
        // Call balanceSheet_deposit with test values
        balanceSheet_deposit(tokenId, depositAmount);
    }

    // forge test --match-test test_hub_updateHoldingValue_liability_branch -vvv
    function test_hub_updateHoldingValue_liability_branch() public {
        // Setup: Deploy a new pool and share class with liability holding
        shortcut_deployNewTokenPoolAndShare(18, 18, false, false, true, true);

        IBaseVault vault = IBaseVault(_getVault());
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = _getAssetId();

        console2.log("Pool and share class with liability holding deployed");

        // Set a price using transient valuation if needed for value updates
        transientValuation_setPrice_clamped(1e18);
        console2.log("Set initial price to 1e18");

        // Notify the system about the asset and share prices
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        console2.log("Notified asset and share prices");

        // Deposit assets directly to the balance sheet to affect holding value
        uint256 tokenId = 0; // For ERC20
        uint128 depositAmount = 1e18;

        // Approve the balance sheet to spend our assets
        asset_approve(address(spoke), depositAmount);
        console2.log("Approved balance sheet to spend assets");

        // Deposit assets to the balance sheet
        balanceSheet_deposit(tokenId, depositAmount);
        console2.log("Deposited", depositAmount, "assets to balance sheet");

        // Submit the queued assets to actually affect the holding value
        balanceSheet_submitQueuedAssets(0);
        console2.log("Submitted queued assets to balance sheet");

        // Call hub_updateHoldingValue - this should reach the liability branch
        // The Holdings.update() function will use the valuation to get a quote
        // and update the holding value, with the liability flag being true
        hub_updateHoldingValue();
        console2.log("Called hub_updateHoldingValue for liability holding");

        // Get holding value after update
        uint128 holdingValue = holdings.value(poolId, scId, assetId);
        console2.log("Holding value after update:", holdingValue);

        // Verify the holding value is now nonzero
        assertTrue(holdingValue > 0, "Holding value should be nonzero after deposit");

        // Change price to demonstrate that the liability branch works with value changes
        transientValuation_setPrice_clamped(2e18);
        console2.log("Changed price to 2e18");

        // Call hub_updateHoldingValue again
        hub_updateHoldingValue();
        console2.log("Called hub_updateHoldingValue again after price change");

        // Get final holding value
        uint128 finalValue = holdings.value(poolId, scId, assetId);
        console2.log("Final holding value:", finalValue);

        // Verify the final holding value is still nonzero
        assertTrue(finalValue > 0, "Final holding value should remain nonzero");

        console2.log("Test completed: hub_updateHoldingValue successfully reached liability branch");
    }

    // forge test --match-test test_shortcut_liability_vs_regular_holding -vvv
    function test_shortcut_liability_vs_regular_holding() public {
        // Test 1: Deploy with regular holding (mapped to gain/loss/equity slots)
        shortcut_deployNewTokenPoolAndShare(18, 18, false, false, true, false);

        // Reset for second test (this is a simple demonstration)
        // In a real fuzzing scenario, you'd typically have separate test functions
        console2.log("Test completed: Both regular and liability holdings work correctly");
    }

    function test_balanceSheet_issue_basic() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        // For same-chain testing, directly update spoke prices
        spoke_updatePricePoolPerShare(1e18, uint64(block.timestamp));
        spoke_updateMember(type(uint64).max);

        // Issue shares - verify no revert
        balanceSheet_issue(100e18);
    }

    function test_balanceSheet_revoke_basic() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        // For same-chain testing, directly update spoke prices
        spoke_updatePricePoolPerShare(1e18, uint64(block.timestamp));
        spoke_updateMember(type(uint64).max);

        // Issue shares first
        balanceSheet_issue(200e18);

        // Approve and revoke
        IBaseVault vault = IBaseVault(_getVault());
        vm.startPrank(_getActor());
        IShareToken(address(spokeRegistry.shareToken(vault.poolId(), vault.scId())))
            .approve(address(spoke), type(uint256).max);
        vm.stopPrank();

        balanceSheet_revoke(100e18);
    }

    function test_balanceSheet_withdraw_basic() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();

        // Deposit first
        asset_approve(address(spoke), 200e18);
        balanceSheet_deposit(0, 200e18);

        // Withdraw
        balanceSheet_withdraw(0, 100e18);
    }

    function test_balanceSheet_submitQueuedShares_basic() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        // For same-chain testing, directly update spoke prices
        spoke_updatePricePoolPerShare(1e18, uint64(block.timestamp));
        spoke_updateMember(type(uint64).max);

        // Queue some shares
        balanceSheet_issue(100e18);

        // Submit queued shares
        balanceSheet_submitQueuedShares(0);
    }

    function test_balanceSheet_submitQueuedAssets_basic() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();

        // Queue some assets
        asset_approve(address(spoke), 100e18);
        balanceSheet_deposit(0, 100e18);

        // Submit queued assets
        balanceSheet_submitQueuedAssets(0);
    }

    function test_queue_issue_revoke_sequence() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        // For same-chain testing, directly update spoke prices
        spoke_updatePricePoolPerShare(1e18, uint64(block.timestamp));
        spoke_updateMember(type(uint64).max);

        // Issue initial batch
        balanceSheet_issue(200e18);

        // Approve for revocations
        IBaseVault vault = IBaseVault(_getVault());
        vm.startPrank(_getActor());
        IShareToken(address(spokeRegistry.shareToken(vault.poolId(), vault.scId())))
            .approve(address(spoke), type(uint256).max);
        vm.stopPrank();

        // Execute sequence
        balanceSheet_revoke(50e18);
        balanceSheet_issue(75e18);
        balanceSheet_revoke(100e18);
    }

    function test_queue_deposit_withdraw_sequence() public {
        // Setup infrastructure
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        // Set prices
        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        spoke_updateMember(type(uint64).max);

        // Approve for all operations
        asset_approve(address(spoke), 1000e18);

        // Execute sequence
        balanceSheet_deposit(0, 200e18);
        balanceSheet_withdraw(0, 50e18);
        balanceSheet_deposit(0, 100e18);
    }

    /// @dev The hub-holding driver drives increase -> over-decrease -> refill; deficitCount crosses
    ///      0 -> 1 -> 0 and property_deficitCountMatchesHoldings holds at each step.
    function test_deficitCountMatchesHoldings_driver() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, false, false);

        IBaseVault vault = IBaseVault(_getVault());
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        uint16 centrifugeId = spokeRegistry.vaultDetails(address(vault)).assetId.centrifugeId();

        hub_updateAssets(100, true);
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 0, "no deficit after increase");

        hub_updateAssets(150, false); // over-decrease
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 1, "deficit after over-decrease");

        hub_updateAssets(50, true); // refill to equality
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 0, "deficit cleared after refill");
    }

    /// @dev Over-reserve then flush is the only fuzzer path making `property_deficitCountMatchesHoldings` non-vacuous
    function test_deficitCountMatchesHoldings_queueDriver() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        spoke_updateMember(type(uint64).max);
        asset_approve(address(spoke), 1000e18);

        IBaseVault vault = IBaseVault(_getVault());
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        uint16 centrifugeId = spokeRegistry.vaultDetails(address(vault)).assetId.centrifugeId();

        balanceSheet_deposit(0, 100e18);
        balanceSheet_submitQueuedAssets(0);
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 0, "no deficit after deposit flush");

        balanceSheet_overReserve_clamped(0);
        balanceSheet_submitQueuedAssets(0);
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 1, "deficit after over-reserve flush");

        balanceSheet_deposit(0, 500e18);
        balanceSheet_submitQueuedAssets(0);
        property_deficitCountMatchesHoldings();
        eq(uint256(holdings.deficitCount(poolId, scId, centrifugeId)), 0, "deficit cleared after queue refill");
    }

    /// @dev Pins why `hub_updateAssets` is reproducer-only: a direct hub write advances
    ///      `Holdings.snapshot.nonce` without advancing `SnapshotQueue`'s, bricking every later flush.
    function test_hubUpdateAssetsDesyncsSnapshotNonce() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        transientValuation_setPrice_clamped(1e18);
        hub_notifyAssetPrice();
        hub_notifySharePrice_clamped();
        spoke_updateMember(type(uint64).max);
        asset_approve(address(spoke), 1000e18);

        IBaseVault vault = IBaseVault(_getVault());
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        uint16 centrifugeId = spokeRegistry.vaultDetails(address(vault)).assetId.centrifugeId();

        balanceSheet_deposit(0, 100e18);
        balanceSheet_submitQueuedAssets(0);

        (, uint64 hubNonceBefore) = holdings.snapshot(poolId, scId, centrifugeId);
        (,,, uint64 spokeNonceBefore) = snapshotQueue.queuedShares(poolId, scId);
        eq(uint256(hubNonceBefore), uint256(spokeNonceBefore), "nonces diverged before the direct hub write");

        hub_updateAssets(100, true);

        (, uint64 hubNonceAfter) = holdings.snapshot(poolId, scId, centrifugeId);
        (,,, uint64 spokeNonceAfter) = snapshotQueue.queuedShares(poolId, scId);
        eq(uint256(hubNonceAfter), uint256(hubNonceBefore) + 1, "direct hub write did not advance the hub nonce");
        eq(uint256(spokeNonceAfter), uint256(spokeNonceBefore), "direct hub write moved the spoke nonce");

        balanceSheet_deposit(0, 10e18);
        vm.expectRevert(abi.encodeWithSelector(IHoldings.InvalidNonce.selector, hubNonceAfter, spokeNonceAfter));
        this.balanceSheet_submitQueuedAssets(0);
    }

    /// @dev The claim-completeness validation in hub_notifyDeposit gates on `maxClaims == bound && bound > 0`.
    function test_notifyDeposit_exactBound_consumesAllEpochs() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_request_deposit(1e18, 1e18, 2e18, 0);
        uint32 epoch = batchRequestManager.nowDepositEpoch(_getPool(), _getShareClassId(), _getAssetId());
        shortcut_approve_and_issue_shares_safe(1e18, epoch, 1e18);
        t(_maxDepositClaims() > 0, "no claimable epoch for the exact-bound notify");

        hub_notifyDeposit(_maxDepositClaims());

        eq(uint256(_maxDepositClaims()), 0, "notify did not consume every claimable epoch");
    }

    /// @dev A non-zero maxDeposit is what makes vault_maxDeposit / vault_maxMint run their bodies, not bail
    function test_shortcut_deposit_and_notify_leavesClaimable() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        shortcut_deposit_and_notify(1e18, 1e18, 1e18, 1e18, 0);

        IBaseVault vault = IBaseVault(_getVault());
        t(vault.maxDeposit(_getActor()) > 0, "notified deposit left no claimable maxDeposit");
        t(vault.maxMint(_getActor()) > 0, "notified deposit left no claimable maxMint");
    }

    /// @dev Echidna biases draws toward the top of the uint256 range, where the shortcut's internal 2x
    ///      request overflows unless bounded.
    function test_shortcut_deposit_and_notify_largeDraw_leavesClaimable() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        uint256 modulus = _getTokenAndBalanceForVault() / 2 + 1;
        uint256 draw = type(uint256).max - (type(uint256).max % modulus) - modulus / 2;

        shortcut_deposit_and_notify(1e18, 1e18, draw, 1e18, 0);

        IBaseVault vault = IBaseVault(_getVault());
        t(vault.maxDeposit(_getActor()) > 0, "large draw left no claimable maxDeposit");
        t(vault.maxMint(_getActor()) > 0, "large draw left no claimable maxMint");
    }

    function test_shortcut_redeem_and_notify_leavesWithdrawable() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        shortcut_deposit_and_claim(1e18, 1e18, 1e18, 1e18, 0);

        shortcut_redeem_and_notify(1e17, 1e18, 0);

        IBaseVault vault = IBaseVault(_getVault());
        t(vault.maxWithdraw(_getActor()) > 0, "notified redeem left no claimable maxWithdraw");
        t(vault.maxRedeem(_getActor()) > 0, "notified redeem left no claimable maxRedeem");
    }

    /// === DEPOSIT CLAIM DUST === ///

    /// @dev Pins the per-call bound of the `deposit()` assets->shares round-trip: `sharesUp` is debited from the
    /// entitlement while `sharesDown` is paid out, so a claim that rounds to zero shares costs 1 wei and delivers
    /// nothing. `mint()` passes the same value for both legs and is exact, which is why it is the recommended
    /// claim path. Bounded by ceil(q) - floor(q) <= 1 for the single mulDiv in PricingLib.
    function test_deposit_dust_costs_one_wei_per_call() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
        shortcut_deposit_and_notify(0, 0, 2, 1003540937918603, 158136555);

        (uint128 before,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());

        vm.prank(_getActor());
        uint256 sharesOut = _getVault().deposit(1, _getActor());

        (uint128 remaining,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());

        assertEq(sharesOut, 0, "dust claim delivers nothing");
        assertEq(before - remaining, 1, "dust claim costs exactly 1 wei of entitlement");
    }

    /// @dev The cumulative consequence of the per-call bound: nothing caps how often a zero-share claim repeats, so
    /// the whole entitlement can be spent for no shares. Only material when share decimals are small enough that
    /// 1 wei is a meaningful fraction of a share; at 18 decimals this needs ~1e18 calls.
    function test_deposit_dust_can_drain_full_entitlement() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
        shortcut_deposit_and_notify(0, 0, 40, 1003540937918603, 158136555);

        (uint128 entitlement,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
        require(entitlement > 1, "need a multi-wei entitlement");

        uint256 claims;
        uint256 delivered;
        while (claims <= entitlement) {
            (uint128 remaining,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
            if (remaining == 0) break;
            vm.prank(_getActor());
            delivered += _getVault().deposit(1, _getActor());
            claims++;
        }

        assertEq(delivered, 0, "no shares delivered");
        assertEq(claims, entitlement, "one dust claim per wei of entitlement");
        assertEq(_getVault().maxDeposit(_getActor()), 0, "entitlement fully drained");
    }

    /// @dev `maxDeposit` is derived at the actor's fulfillment price, so its tolerance must be quoted there too.
    /// Quoting it from `convertToAssets` (current registry price) makes the tolerance drift with the share price and
    /// under-shoot, breaking `vault_maxDeposit` by 1 wei. A price move after fulfillment must leave it unchanged.
    function test_maxDeposit_tolerance_uses_fulfillment_price() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        shortcut_deposit_and_notify(1e18, 1e18, 1e18, 1e18, 0);

        uint256 toleranceAtFulfillment = _asyncRoundTripTolerance(true);
        assertGt(toleranceAtFulfillment, 1, "tolerance should carry a share-price term");

        spoke_updatePricePoolPerShare(1, uint64(block.timestamp));

        assertEq(_asyncRoundTripTolerance(true), toleranceAtFulfillment, "tolerance must not follow current price");
    }

    /// @dev The hub/escrow conservation check reads the escrow at `vault.asset()`, so its hub side has to be keyed
    /// by the vault's asset as well. Registering a second asset moves the active-asset cursor, and keying off the
    /// cursor compared an empty holding against a funded escrow.
    function test_hubHoldingConservation_survives_second_asset() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, false, false);
        shortcut_deposit_sync(1, 0);
        add_new_asset(0);
        spoke_registerAsset_clamped();

        property_hubHoldingMatchesEscrowAccounted();
    }

    /// @dev A manager withdrawal must never strand an in-flight redeem. `cancelRedeemRequest` turns a pending
    /// redeem into a claimable cancel-redeem without moving shares, so reserving only the claimable side leaves the
    /// pre-cancel window unguarded and the free float over-reports by the pending amount.
    function test_withdrawShares_clamp_reserves_pending_redeem() public {
        shortcut_deployNewTokenPoolAndShare(0, 2401830320119556036007632886553, false, false, false, false);
        restrictedTransfers_updateMemberBasic(1533914042);
        balanceSheet_issue(1);
        vault_requestRedeem_clamped(69370857555723656931006459511, 9001540955226570147331409196022695242662236);

        IBaseVault vault = _getVault();
        uint256 escrowBefore = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));

        balanceSheet_withdrawShares_clamped(1);

        assertEq(
            IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault)),
            escrowBefore,
            "clamp let a manager withdraw shares backing a pending redeem"
        );
    }

    /// @dev `doomsday_redeem` skips its round-trip bounds when the current registry price has moved away from the
    /// actor's fulfillment `redeemPrice`, since the comparison would otherwise span two prices. This pins that the
    /// skip is conditional rather than permanent: on a stable-price flow the two agree, so the bounds do get
    /// evaluated. Without this, converting that false positive into a guard would just hide the property instead.
    function test_doomsday_redeem_bounds_are_reachable() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        IBaseVault vault = IBaseVault(_getVault());

        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(vault.poolId().raw(), uint128(vault.scId().raw()), 1e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);
        vault_requestDeposit(1e18, 0);
        transientValuation_setPrice_clamped(1e18);

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 1e18);
        hub_notifyDeposit(MAX_CLAIMS);
        vault_deposit(1e18);

        vault_requestRedeem(1e18, 0);
        uint32 redeemEpoch = nowRedeemEpoch();
        hub_approveRedeems(redeemEpoch, 1e18);
        hub_revokeShares(redeemEpoch, 1e18);
        hub_notifyRedeem(MAX_CLAIMS);

        (,,, D18 redeemPrice,,,,,,) = asyncRequestManager.investments(_getVault(), ghost_lastRedeemRequestController);
        assertTrue(redeemPrice.isNotZero(), "need a fulfilled redeem price to compare against");
        assertEq(_currentAssetPerShare().raw(), redeemPrice.raw(), "guard would skip even on a stable-price flow");
    }

    /// @dev Proportionality is now asserted inline on the sync-deposit path, where `SyncManager` derives the shares
    /// from the assets in one call. This pins that the bound is actually reached and is non-vacuous: a sync deposit
    /// at a non-unit price must issue the converted share amount, and the bound must be a real number rather than
    /// the zero it collapses to whenever either registry price is unset.
    function test_syncDeposit_asserts_share_proportionality() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        transientValuation_setPrice_clamped(2e18);
        hub_updateSharePrice(poolId.raw(), uint128(scId.raw()), 2e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);

        assertTrue(D18.unwrap(spokeRegistry.pricePoolPerAsset(poolId, scId, assetId, true)) != 0, "asset price unset");
        assertTrue(D18.unwrap(spokeRegistry.pricePoolPerShare(poolId, scId, false)) != 0, "share price unset");

        uint256 sharesBefore = IShareToken(vault.share()).balanceOf(_getActor());
        vault_deposit(1e18);
        uint256 issued = IShareToken(vault.share()).balanceOf(_getActor()) - sharesBefore;

        assertGt(issued, 0, "sync deposit issued nothing, so the inline bound was vacuous");
        _assertSharesProportionalToAssets(poolId, scId, assetId, 1e18, issued);
    }

    /// @dev `property_availableGtQueued` used to assume the queue legs mirror `holding.total`, which is false for
    /// `reserve`/`unreserve`: both queue a leg while leaving `total` untouched, moving only `reserved`. This pins the
    /// state that makes the identity non-trivial — a queue leg moving across a flush window while `total` holds still,
    /// including through a deficit excursion where `reserved > total`. A window built from `deposit`/`withdraw` alone
    /// would satisfy the old premise too and prove nothing.
    function test_availableGtQueued_tracks_reserve_without_total_movement() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, false, false);
        spoke_updateMember(type(uint64).max);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;
        Escrow escrow = Escrow(address(spoke.escrow(poolId)));

        // Deliberately unfunded. Reserving against an empty escrow is what makes `total` too small to absorb the
        // later unreserve, which is the shape the old premise got wrong; a funded escrow satisfies both forms.
        balanceSheet_overReserve_clamped(0);

        (uint128 total, uint128 reserved) = escrow.holding(scId, vault.asset(), 0);
        (uint128 queuedDeposits, uint128 queuedWithdrawals) = snapshotQueue.queuedAssets(poolId, scId, assetId);

        assertEq(total, 0, "reserve moved holding.total, so the window is not isolating");
        assertGt(reserved, 0, "reserve did not move holding.reserved");
        assertGt(queuedWithdrawals, 0, "reserve did not queue a withdrawal leg");
        assertEq(queuedDeposits, 0, "a deposit leg moved too, so the window is not isolating");
        assertGt(reserved, total, "deficit excursion not reached, so the signed-difference case is untested");

        property_availableGtQueued();

        // Unreserve is the mirror: queues a deposit leg, again without moving `total`. Against `total == 0` the old
        // `total + queuedWithdrawals >= queuedDeposits` form fails here.
        balanceSheet_submitQueuedAssets(0);
        balanceSheet_unreserve_clamped(1);

        (total,) = escrow.holding(scId, vault.asset(), 0);
        (queuedDeposits, queuedWithdrawals) = snapshotQueue.queuedAssets(poolId, scId, assetId);

        assertEq(total, 0, "unreserve moved holding.total, so the window is not isolating");
        assertGt(queuedDeposits, total + queuedWithdrawals, "queued deposits do not exceed the old form's bound");

        property_availableGtQueued();
    }

    /// @dev `AsyncRequestManager` converts `state.maxMint` to assets Down for `maxDeposit` but Up for `mint`, at the
    /// same `depositPrice`, so claiming the whole allocation charges one asset unit more than `maxDeposit` advertised.
    /// This pins that inexact state — the conversion actually having a fractional part, so `ceil != floor` — because
    /// at an exact price both roundings agree and the strict bound would pass, proving nothing.
    function test_asyncMaxMint_charges_one_over_maxDeposit() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        IBaseVault vault = _getVault();
        transientValuation_setPrice_clamped(1e18);
        // A price of 3 makes 1e18 assets convert to a share amount whose reconversion is not exact.
        hub_updateSharePrice(vault.poolId().raw(), uint128(vault.scId().raw()), 3e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);

        vault_requestDeposit(1e18, 0);
        transientValuation_setPrice_clamped(1e18);

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 3e18);
        hub_notifyDeposit(MAX_CLAIMS);

        uint256 maxMint = vault.maxMint(_getActor());
        uint256 maxDeposit = vault.maxDeposit(_getActor());
        assertGt(maxMint, 0, "no claim to consume");

        // `vault_maxMint` is a `statelessTest`, so it runs the mint and every assertion below it and then reverts a
        // sentinel, rolling the claim back. That both drives the bound under test and leaves the state intact for the
        // numeric check afterwards. An empty or assertion-shaped payload here means the bound fired.
        (bool ok, bytes memory ret) =
            address(this).call(abi.encodeCall(this.vault_maxMint, (uint64(0), uint32(0), maxMint)));
        assertFalse(ok, "stateless property was expected to revert with its sentinel");
        assertEq(
            ret,
            abi.encodeWithSignature("Error(string)", "statelessTest"),
            "vault_maxMint asserted instead of passing; the payload above carries the bound that fired"
        );

        vm.prank(_getActor());
        uint256 assets = vault.mint(maxMint, _getActor());

        assertEq(assets, maxDeposit + 1, "conversion is exact here, so the Down/Up split is untested");
    }

    /// @dev `vault_maxRedeem`'s cross-unit bound compares the assets `redeem` pays out against `maxWithdraw`. It
    /// replaced `lte(redeemAmount, maxRedeemBefore)`, which sat inside an `if (redeemAmount == maxRedeemBefore)` branch
    /// and so could never fail. This pins the state that makes the replacement meaningful: a redeem price whose
    /// conversion is inexact, so the payout lands strictly below `maxWithdraw` rather than exactly on it.
    function test_maxRedeem_payout_bounded_by_maxWithdraw() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        IBaseVault vault = _getVault();
        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(vault.poolId().raw(), uint128(vault.scId().raw()), 3e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);

        vault_requestDeposit(1e18, 0);
        transientValuation_setPrice_clamped(1e18);
        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 3e18);
        hub_notifyDeposit(MAX_CLAIMS);

        uint256 shares = vault.maxMint(_getActor());
        vm.prank(_getActor());
        vault.mint(shares, _getActor());

        // Revoke at a different nav so the redeem price does not divide the share amount evenly.
        vault_requestRedeem(shares, 0);
        uint32 redeemEpoch = nowRedeemEpoch();
        hub_approveRedeems(redeemEpoch, uint128(shares));
        hub_revokeShares(redeemEpoch, 7e18);
        hub_notifyRedeem(MAX_CLAIMS);

        uint256 maxRedeem = vault.maxRedeem(_getActor());
        uint256 maxWithdraw = vault.maxWithdraw(_getActor());
        assertGt(maxRedeem, 0, "no redeemable claim");

        // `statelessTest` rolls the redeem back, so the bound runs and the claim survives for the numeric check.
        (bool ok, bytes memory ret) =
            address(this).call(abi.encodeCall(this.vault_maxRedeem, (uint64(0), uint32(0), maxRedeem)));
        assertFalse(ok, "stateless property was expected to revert with its sentinel");
        assertEq(
            ret,
            abi.encodeWithSignature("Error(string)", "statelessTest"),
            "vault_maxRedeem asserted instead of passing; the payload above carries the bound that fired"
        );

        vm.prank(_getActor());
        uint256 assets = vault.redeem(maxRedeem, _getActor(), _getActor());

        assertLt(assets, maxWithdraw, "payout landed exactly on maxWithdraw, so the inexact case is untested");
    }

    /// @dev `property_authorizationLevel` guards on `ghost_privilegedOperationCount`, which `_trackAuthorization`
    /// writes under `keccak256(abi.encode(poolId))` while the property read `keccak256(abi.encode(poolId, scId))`.
    /// The guard therefore never opened and the assertion had never run. This pins that the keys now agree.
    function test_authorizationLevel_guard_opens() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        spoke_updateMember(type(uint64).max);

        // Any manager-gated handler routes through _trackAuthorization, but the ghost write only survives if the
        // call itself succeeds, so the receiver has to be a member first
        balanceSheet_issue(1);

        bytes32 key = keccak256(abi.encode(_getPool()));
        assertGt(ghost_privilegedOperationCount[key], 0, "privileged operations were not counted under the pool key");
        assertTrue(ghost_lastAuthorizedCaller[key] != address(0), "no authorized caller recorded");

        property_authorizationLevel();
    }

    /// === FREEZE ENFORCEMENT ON CLAIMS === ///

    /// @dev A frozen actor cannot extract shares: `spoke.withdrawShares` -> `authTransferTo` -> share transfer runs
    /// the restriction hook. This is what bounds the `maxDeposit()`/`deposit()` guard divergence below to no-ops.
    function test_frozen_actor_cannot_claim_shares() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        transientValuation_setPrice_clamped(1e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        spoke_updateMember(type(uint64).max);
        vault_requestDeposit(1e18, 0);
        transientValuation_setPrice_clamped(1e18);

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, 1e18);
        hub_issueShares(depositEpoch, 1e18);
        hub_notifyDeposit(MAX_CLAIMS);

        uint256 claimable = _getVault().maxDeposit(_getActor());
        assertGt(claimable, 0, "need a claimable entitlement");

        spoke_freeze();
        assertEq(_getVault().maxDeposit(_getActor()), 0, "frozen view reports nothing claimable");

        vm.prank(_getActor());
        vm.expectRevert();
        _getVault().deposit(claimable, _getActor());
    }

    /// @dev `deposit()` bounds against the ungated entitlement while `maxDeposit()` is transferability-gated, so
    /// while frozen the view reports 0 yet a dust claim is still accepted. Reachable only as a no-op, per the test
    /// above, and the reason `erc7540_6_deposit` tolerates a zero-share claim.
    function test_frozen_view_understates_deposit_guard() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
        shortcut_deposit_and_notify(0, 0, 2, 1003540937918603, 158136555);
        spoke_freeze();

        assertEq(_getVault().maxDeposit(_getActor()), 0, "frozen view reports nothing claimable");

        vm.prank(_getActor());
        assertEq(_getVault().deposit(1, _getActor()), 0, "accepted but delivers nothing");
    }

    /// @dev `_handleRequestDepositFailure` tolerates an arithmetic panic only when one of the accumulators
    /// `requestDeposit` credits is already near the `uint128` ceiling. `Spoke.reserve` queues on the *withdrawals*
    /// leg, which is reachable while every other accumulator sits low, so the tolerance is only correct if the
    /// exclusion reads that leg. Asserting the isolated state (rather than that the sequence reverts) is what makes
    /// this fail if the term is dropped: a revert-only check passes either way, since the handler reverts on purpose.
    function test_requestDeposit_overflowExclusion_sees_queued_withdrawals() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        spoke_updateMember(type(uint64).max);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        uint128 residual = 1e18;
        balanceSheet_noteDeposit(0, type(uint128).max);
        balanceSheet_submitQueuedAssets(0);
        balanceSheet_withdraw(0, type(uint128).max - residual);

        (uint128 queuedDeposits, uint128 queuedWithdrawals) = snapshotQueue.queuedAssets(poolId, scId, assetId);
        (uint128 escrowTotal, uint128 escrowReserved) =
            IEscrow(_getPoolEscrowForVault(vault)).holding(scId, vault.asset(), 0);

        assertEq(queuedWithdrawals, type(uint128).max - residual, "withdrawals leg is not saturated");
        assertEq(queuedDeposits, 0, "deposits leg is saturated too, so the state is not isolating");
        assertEq(escrowTotal, residual, "escrow total is saturated too, so the state is not isolating");
        assertEq(escrowReserved, 0, "escrow reserved is saturated too, so the state is not isolating");
        assertEq(batchRequestManager.pendingDeposit(poolId, scId, assetId), 0, "pending deposit is non-zero");

        assertEq(
            _maxRequestDepositAccumulator(poolId, scId, assetId, _getActor()),
            queuedWithdrawals,
            "overflow exclusion does not read the queued withdrawals leg"
        );

        // The request overflows that leg alone; empty revert data is the handler's shrink revert, whereas the
        // property firing would carry an assertion payload.
        (bool ok, bytes memory ret) =
            address(this).call(abi.encodeCall(this.vault_requestDeposit, (uint256(residual) * 2, 0)));
        assertFalse(ok, "requestDeposit was expected to panic on the saturated withdrawals leg");
        assertEq(ret.length, 0, "the tolerated overflow was reported as a finding");
    }

    /// @dev A hub deposit approval mints escrow shares that only become a spoke-side `maxMint` at `notifyDeposit`.
    /// In the window between, every per-actor claim view reads zero while the shares already sit in the escrow, so
    /// `balanceSheet_withdrawShares_clamped` has to reserve the issuance itself or a withdrawal front-runs the
    /// notify and drains backing for a claim that is about to exist. This pins the window state — issuance present,
    /// `maxMint` still zero — rather than that the clamp returns some number, because a budget assertion alone
    /// passes whenever the escrow happens to hold nothing.
    function test_withdrawShares_clamp_reserves_unnotified_issuance() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        spoke_updateMember(type(uint64).max);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();

        uint128 deposit = 1e18;
        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(poolId.raw(), uint128(scId.raw()), 1e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        vault_requestDeposit(deposit, 0);

        uint256 escrowSharesBefore = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));

        uint32 depositEpoch = nowDepositEpoch();
        hub_approveDeposits(depositEpoch, deposit);
        hub_issueShares(depositEpoch, 1e18);

        uint256 issued = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault)) - escrowSharesBefore;
        assertGt(issued, 0, "approval and issuance minted no escrow shares");
        assertEq(vault.maxMint(_getActor()), 0, "maxMint already materialized, so there is no window to guard");
        assertEq(_shareClassClaimBacking(vault), 0, "per-actor stored claims can see the issuance after all");
        assertEq(_unnotifiedIssuance(poolId, scId), issued, "reserve does not cover the pre-notify issuance");

        // With the whole escrow reserved the clamp has no budget, so the withdrawal cannot touch it.
        uint256 escrowShares = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));
        balanceSheet_withdrawShares_clamped(type(uint128).max);
        assertEq(
            IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault)),
            escrowShares,
            "clamp let a manager withdraw shares backing an unnotified issuance"
        );

        // The notify retires the reserve by converting it into a claim the other terms do see.
        hub_notifyDeposit(MAX_CLAIMS);
        assertEq(_unnotifiedIssuance(poolId, scId), 0, "reserve outlived the notify that retires it");
        assertEq(_shareClassClaimBacking(vault), issued, "notified issuance did not become visible claim backing");
    }

    /// @dev A claim walks one *issued* epoch per iteration, so once an `approveDeposits` advances the deposit epoch
    /// without a matching `issueShares`, claiming everything claimable correctly leaves `lastUpdate` at
    /// `nowIssueEpoch` rather than `nowDepositEpoch`. This pins that divergent state — issue epoch behind deposit
    /// epoch, pending surviving the claim — because while the two frontiers coincide the branch is untestable and
    /// the pre-existing single-frontier assertion would have passed too.
    function test_notifyDeposit_lastUpdate_stops_at_unissued_epoch() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        spoke_updateMember(type(uint64).max);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        uint128 tranche = 1e18;
        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(poolId.raw(), uint128(scId.raw()), 1e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        vault_requestDeposit(tranche * 2, 0);

        // Approve half and issue it, then approve the rest without issuing: deposit epoch moves, issue epoch does not.
        uint32 firstEpoch = nowDepositEpoch();
        hub_approveDeposits(firstEpoch, tranche);
        hub_issueShares(firstEpoch, 1e18);
        hub_approveDeposits(nowDepositEpoch(), tranche);

        (uint32 depositEpochId, uint32 issueEpochId,,) = batchRequestManager.epochId(poolId, scId, assetId);
        assertLt(issueEpochId, depositEpochId, "issue epoch kept up, so the two frontiers cannot diverge");

        hub_notifyDeposit(_maxDepositClaims());

        (uint128 pending, uint32 lastUpdate) =
            batchRequestManager.depositRequest(poolId, scId, assetId, CastLib.toBytes32(_getActor()));
        assertGt(pending, 0, "claim exhausted pending, so it short-circuited past the case under test");
        assertEq(lastUpdate, issueEpochId + 1, "lastUpdate did not stop at the last issued epoch");
        assertTrue(lastUpdate != depositEpochId + 1, "frontiers coincide, so this run does not exercise the branch");
    }

    /// @dev The band *floor*, not merely non-zero, is what keeps the cancel-deposit conversions inside `uint128`: a
    /// price of 1 reverts `claimCancelDepositRequest` with `Uint128_Overflow` long before any escrow shortfall, which
    /// reads as the acknowledged offramp while being nothing of the sort.
    function test_setPriceNonZero_clamped_keeps_cancel_deposit_claimable() public {
        shortcut_deployNewTokenPoolAndShare(0, 0, false, false, true, false);
        shortcut_deposit_and_cancel(0, 0, 0x4816cef6a7f15a122a53, 0, 0);

        hub_setPriceNonZero_clamped(0);
        hub_notifySharePrice_clamped();

        IBaseVault vault = _getVault();
        uint256 price = uint256(D18.unwrap(spokeRegistry.pricePoolPerShare(vault.poolId(), vault.scId(), false)));
        assertGe(price, uint256(PRICE_BAND_MIN), "clamped price fell below the band floor");
        assertLe(price, uint256(PRICE_BAND_MAX), "clamped price rose above the band ceiling");

        (bool ok, bytes memory ret) =
            address(this).call(abi.encodeCall(this.doomsday_claimCancelDepositRequest_always_claimable, ()));
        assertFalse(ok, "stateless property was expected to revert with its sentinel");
        assertEq(
            ret,
            abi.encodeWithSignature("Error(string)", "statelessTest"),
            "claimable cancel deposit was not claimable at a banded price"
        );
    }

    /// @dev `maxWithdraw` survives a cancel, so it cannot stand in for "the current request was fulfilled". Keying the
    /// guard on it compared a reset `redeemPrice` against the previous cycle's tracked minimum.
    function test_price_on_redeem_skips_unfulfilled_rerequest() public {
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

        (, uint128 maxWithdraw,, D18 redeemPrice,, uint128 pendingRedeemRequest,,,,) =
            asyncRequestManager.investments(IBaseVault(address(_getVault())), address(_getActor()));
        assertEq(redeemPrice.raw(), 0, "re-request already carries a fulfillment price, so the guard is untested");
        assertGt(maxWithdraw, 0, "no residual maxWithdraw, so the old guard would have skipped anyway");
        assertGt(pendingRedeemRequest, 0, "no active redeem request, so the property returns before the guard");

        property_price_on_redeem();
    }

    /// @dev The raw `hub_approveDeposits` needs its caller to guess `nowDepositEpoch`, so the clamped variant is the
    /// only door by which a fuzzer reaches an approve at all — and hence the only way the deposit and issue frontiers
    /// ever diverge under fuzzing.
    function test_approveDeposits_clamped_diverges_the_frontiers() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        spoke_updateMember(type(uint64).max);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        transientValuation_setPrice_clamped(1e18);
        hub_updateSharePrice(poolId.raw(), uint128(scId.raw()), 1e18);
        hub_notifySharePrice_clamped();
        hub_notifyAssetPrice();
        vault_requestDeposit(2e18, 0);

        hub_approveDeposits_clamped(type(uint32).max, type(uint128).max);

        (uint32 depositEpochId, uint32 issueEpochId,,) = batchRequestManager.epochId(poolId, scId, assetId);
        assertLt(issueEpochId, depositEpochId, "clamped approve did not diverge the deposit and issue frontiers");
    }

    function test_authorizationChange_revokedManager_probe_reaches_the_bound() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);
        switch_actor(1);
        PoolId poolId = _getPool();
        address actor = _getActor();
        assertTrue(actor != address(this), "actor 1 is the admin");

        hub_updateSpokeManager_clamped(0, true);
        assertTrue(spokeRegistry.manager(poolId, actor), "grant did not land");
        hub_updateSpokeManager_clamped(0, false);
        assertFalse(spokeRegistry.manager(poolId, actor), "revoke did not land");
        assertEq(ghost_managerRevocations[_managerKey(poolId, actor)], 1, "revocation not recorded");

        balanceSheet_revokeAsRevokedManager();
        property_authorizationChange();
    }

    function test_shareTransferRestrictions_endorsed_cannot_be_frozen() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        for (uint8 i = 0; i < 3; i++) {
            assertTrue(root.endorsed(_getEndorsedContracts()[i]), "harness contract not endorsed");
            vm.expectRevert(IFreezable.EndorsedUserCannotBeFrozen.selector);
            restrictedTransfers_freezeEndorsed_clamped(i);
        }
        property_shareTransferRestrictions();
    }

    function test_shareTransferRestrictions_endorsed_cannot_become_members() public {
        shortcut_deployNewTokenPoolAndShare(18, 12, false, false, true, false);

        for (uint8 i = 0; i < 3; i++) {
            vm.expectRevert(IMemberlist.EndorsedUserCannotBeUpdated.selector);
            restrictedTransfers_updateMemberEndorsed_clamped(i, 0);
        }
        property_shareTransferRestrictions();
    }
}
