// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// Recon Deps

import {CastLib} from "../../../../src/misc/libraries/CastLib.sol";

import {Escrow} from "../../../../src/core/spoke/Escrow.sol";
import {PoolId} from "../../../../src/core/types/PoolId.sol";
import {AssetId} from "../../../../src/core/types/AssetId.sol";
import {ShareClassId} from "../../../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../../../src/core/spoke/interfaces/IEscrow.sol";
import {ManagerKind} from "../../../../src/core/messaging/libraries/MessageLib.sol";
import {IHubRequestManager} from "../../../../src/core/hub/interfaces/IHubRequestManager.sol";

import {IBaseVault} from "../../../../src/vaults/interfaces/IBaseVault.sol";

import {BatchRequestManagerHarness} from "../mocks/BatchRequestManagerHarness.sol";

import {vm} from "@chimera/Hevm.sol";
import {OpType} from "../BeforeAfter.sol";
import {Properties} from "../properties/Properties.sol";
import {MAX_MESSAGE_COST} from "../../../utils/GasConstants.sol";
import {BaseTargetFunctions} from "@chimera/BaseTargetFunctions.sol";

// Dependencies

// Test Utils

abstract contract HubTargets is BaseTargetFunctions, Properties {
    // ═══════════════════════════════════════════════════════════════
    // TARGET FUNCTIONS - Public entry points for invariant testing
    // ═══════════════════════════════════════════════════════════════
    uint128 constant GAS = MAX_MESSAGE_COST;

    // Struct to reduce stack pressure in complex functions
    struct NotifyDepositParams {
        address actor;
        PoolId poolId;
        ShareClassId scId;
        AssetId assetId;
        bytes32 investor;
        uint32 maxClaims;
        bool hasClaimedAll;
        uint128 pendingBeforeSCM;
        uint128 queuedDepositAmountBefore;
        uint256 maxMintBefore;
        bool isCancellingBefore;
    }

    /// CUSTOM TARGET FUNCTIONS - Add your own target functions here ///

    // NOTE: this notifies for all epochs until all have been claimed
    function hub_notifyDeposit_clamped(uint32 maxClaims) public {
        // Clamp maxClaims to valid range
        bytes32 investor = CastLib.toBytes32(_getActor());
        PoolId poolId = _getVault().poolId();
        ShareClassId scId = _getVault().scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(_getVault())).assetId;

        uint32 maxClaimsBound = batchRequestManager.maxDepositClaims(poolId, scId, investor, assetId);
        maxClaims = uint32(between(maxClaims, 0, maxClaimsBound));

        hub_notifyDeposit(maxClaims);
    }

    // NOTE: this notifies for all epochs until all have been claimed
    function hub_notifyRedeem_clamped(uint32 maxClaims) public {
        // Clamp maxClaims to valid range
        bytes32 investor = CastLib.toBytes32(_getActor());
        PoolId poolId = _getVault().poolId();
        ShareClassId scId = _getVault().scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(_getVault())).assetId;

        uint32 maxClaimsBound = batchRequestManager.maxRedeemClaims(poolId, scId, investor, assetId);
        maxClaims = uint32(between(maxClaims, 0, maxClaimsBound));

        hub_notifyRedeem(maxClaims);
    }

    /// AUTO GENERATED TARGET FUNCTIONS - WARNING: DO NOT DELETE OR MODIFY THIS LINE ///

    // ═══════════════════════════════════════════════════════════════
    // PERMISSIONLESS FUNCTIONS
    // ═══════════════════════════════════════════════════════════════
    function hub_createPool(uint64 poolIdAsUint, address admin, uint128 assetIdAsUint) public returns (PoolId poolId) {
        require(poolCount < RECON_MAX_POOLS, "pool deploy cap");

        return _hub_createPool(poolIdAsUint, admin, assetIdAsUint);
    }

    /// @dev Uncapped, so the one-shot deploy shortcut can never be locked out by the cap
    function _hub_createPool(uint64 poolIdAsUint, address admin, uint128 assetIdAsUint)
        internal
        updateGhosts
        asActor
        returns (PoolId poolId)
    {
        PoolId _poolId = PoolId.wrap(poolIdAsUint);
        AssetId _assetId = AssetId.wrap(assetIdAsUint);

        hub.createPool(_poolId, admin, _assetId);

        _addPool(_poolId.raw());
        poolCount++;

        return _poolId;
    }

    /// @dev The investor is explicitly clamped to one of the actors to make checking properties over all actors easier
    /// @dev Property: After successfully calling claimDeposit for an investor (via notifyDeposit), their
    /// depositRequest[..].lastUpdate equals the nowDepositEpoch for the deposit
    /// @dev Property: Escrow.total increases by exactly totalPaymentAssetAmount
    /// @dev Property: Escrow.reserved does not change during deposit processing
    ///
    /// @notice Deposit Flow Tracking:
    /// - Tracks AsyncRequestManager pending deltas (pendingBeforeARM - pendingAfterARM)
    /// - Tracks maxMint changes for symmetry with redeem flow
    /// - Validates Escrow state changes
    /// - Uses BatchRequestManagerHarness.notifyDepositWithReturn() return values for reliable state tracking
    /// - Updates ghost variables: sumOfFulfilledDeposits, sumOfClaimedDeposits, userDepositProcessed
    function hub_notifyDeposit(uint32 maxClaims) public updateGhostsWithType(OpType.NOTIFY) asActor {
        address actor = _getActor();
        IBaseVault vault = _getVault();
        bytes32 investor = CastLib.toBytes32(actor);

        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        // Calculate max claims
        uint32 maxClaimsBound = batchRequestManager.maxDepositClaims(poolId, scId, investor, assetId);

        // Capture validation state if needed
        bool hasClaimedAll = _hasClaimedAllEpochs(maxClaims, maxClaimsBound);
        uint128 pendingBeforeSCM;
        uint128 queuedDepositAmountBefore;
        uint256 maxMintBefore;
        bool isCancellingBefore;
        if (hasClaimedAll) {
            (pendingBeforeSCM,, maxMintBefore) = _captureDepositStateBefore(investor);
            // Capture queued deposit amount: _postClaimUpdateQueued adds queued.amount
            // back to pending after claim, offsetting the decrease from _claimDeposit
            (isCancellingBefore, queuedDepositAmountBefore) =
                batchRequestManager.queuedDepositRequest(poolId, scId, assetId, investor);
        }

        // Filled field-by-field rather than as one literal: an 11-field literal holds every value live at once and
        // overflows the stack.
        NotifyDepositParams memory params;
        params.actor = actor;
        params.poolId = poolId;
        params.scId = scId;
        params.assetId = assetId;
        params.investor = investor;
        params.maxClaims = maxClaims;
        params.hasClaimedAll = hasClaimedAll;
        params.pendingBeforeSCM = pendingBeforeSCM;
        params.queuedDepositAmountBefore = queuedDepositAmountBefore;
        params.maxMintBefore = maxMintBefore;
        params.isCancellingBefore = isCancellingBefore;

        // Execute call and validation in separate function (fresh stack frame)
        _executeNotifyDepositAndValidate(params);
    }

    function _executeNotifyDepositAndValidate(NotifyDepositParams memory params) private {
        IBaseVault vault = _getVault();

        IEscrow poolEscrow = escrowFactory.escrow(params.poolId);
        address asset = address(vault.asset());
        (uint128 escrowTotalBefore, uint128 escrowReservedBefore) =
            Escrow(address(poolEscrow)).holding(params.scId, asset, 0);

        vm.prank(params.actor);
        (uint128 totalPayoutShareAmount, uint128 totalPaymentAssetAmount, uint128 totalCancelledAssetAmount) = BatchRequestManagerHarness(
                address(batchRequestManager)
            )
            .notifyDepositWithReturn(
                params.poolId, params.scId, params.assetId, params.investor, params.maxClaims, params.actor
            );

        (uint128 escrowTotalAfter, uint128 escrowReservedAfter) =
            Escrow(payable(address(poolEscrow))).holding(params.scId, asset, 0);
        t(
            escrowTotalAfter == escrowTotalBefore,
            "hub_notifyDeposit: Escrow.total must not change (updates happen in approval phase)"
        );
        t(escrowReservedAfter == escrowReservedBefore, "hub_notifyDeposit: Escrow.reserved must not change");

        _updateDepositGhostVariables(totalPayoutShareAmount, totalPaymentAssetAmount, totalCancelledAssetAmount);

        // Handle validation
        if (params.hasClaimedAll) {
            _validateDepositClaimComplete(params, totalPaymentAssetAmount);
        }
    }

    /// @dev Property: After successfully claimRedeem for an investor (via notifyRedeem), their
    /// redeemRequest[..].lastUpdate equals the nowRedeemEpoch for the redemption
    ///
    /// @notice Redeem Flow Tracking:
    /// - Tracks claimable withdrawal deltas (investorClaimableAfter - investorClaimableBefore)
    /// - Tracks share balance changes (investorSharesBefore vs investorSharesAfter)
    /// - Uses BatchRequestManagerHarness.notifyRedeemWithReturn() return values for reliable state tracking
    /// - Updates ghost variables: sumOfWithdrawable, userRedemptionsProcessed, userCancelledRedeems
    function hub_notifyRedeem(uint32 maxClaims) public updateGhostsWithType(OpType.NOTIFY) asActor {
        _executeNotifyRedeem(maxClaims);
    }

    function _executeNotifyRedeem(uint32 maxClaims) private {
        // Setup vault context and investor
        IBaseVault vault = _getVault();
        address actor = _getActor();
        uint256 investorClaimableBefore = asyncRequestManager.maxWithdraw(vault, actor);

        // Execute notifyRedeemWithReturn and get return values
        vm.prank(actor);
        (uint128 totalPayoutAssetAmount, uint128 totalPaymentShareAmount, uint128 totalCancelledShareAmount) = BatchRequestManagerHarness(
                address(batchRequestManager)
            )
            .notifyRedeemWithReturn(
                vault.poolId(),
                vault.scId(),
                spokeRegistry.vaultDetails(address(vault)).assetId,
                CastLib.toBytes32(actor),
                maxClaims,
                actor
            );

        _updateRedeemGhostVariables(
            investorClaimableBefore,
            asyncRequestManager.maxWithdraw(vault, actor),
            totalPaymentShareAmount,
            totalCancelledShareAmount,
            totalPayoutAssetAmount
        );
    }

    // ═══════════════════════════════════════════════════════════════
    // EXECUTION FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    /// @dev Multicall is publicly exposed without access protections so can be called by anyone
    function hub_multicall(bytes[] memory data) public payable updateGhostsWithType(OpType.BATCH) asActor {
        hub.multicall{value: msg.value}(data);
    }

    /// @dev Makes a call directly to the unclamped handler so doesn't include asActor modifier or else would cause
    /// errors with foundry testing
    function hub_multicall_clamped() public payable {
        this.hub_multicall{value: msg.value}(queuedCalls);

        queuedCalls = new bytes[](0);
    }

    // ═══════════════════════════════════════════════════════════════
    // ADMIN FUNCTIONS
    // ═══════════════════════════════════════════════════════════════
    function hub_setRequestManager(
        uint64 poolId,
        bytes16,
        /* shareClassId */
        uint128,
        /* assetId */
        address requestManager
    )
        public
        asAdmin
    {
        hub.setRequestManager{value: GAS}(
            PoolId.wrap(poolId),
            CENTRIFUGE_CHAIN_ID,
            IHubRequestManager(address(batchRequestManager)),
            CastLib.toBytes32(requestManager),
            _getActor()
        );
    }

    function hub_updateSpokeManager(uint16 chainId, uint64 poolId, address manager, bool enable) public asAdmin {
        PoolId pid = PoolId.wrap(poolId);
        bool wasManager = spokeRegistry.manager(pid, manager);

        hub.updateManager{value: GAS}(
            pid, chainId, ManagerKind.Spoke, CastLib.toBytes32(manager), enable, address(this)
        );

        if (wasManager && !spokeRegistry.manager(pid, manager)) ghost_managerRevocations[_managerKey(pid, manager)]++;
    }

    /// @dev Non-admin actors only: the admin's role backs every other manager-gated handler
    function hub_updateSpokeManager_clamped(uint8 actorEntropy, bool enable) public {
        address[] memory actors = _getActors();
        hub_updateSpokeManager(
            CENTRIFUGE_CHAIN_ID, _getPool().raw(), actors[1 + actorEntropy % (actors.length - 1)], enable
        );
    }

    /// @dev Reproducer-only: writing the hub ledger directly desyncs the snapshot nonce from `SnapshotQueue`
    ///      (every later `submitQueued*` reverts `InvalidNonce`) and moves `holdings.amount` with no escrow move
    function hub_updateAssets(uint128 amount, bool isIncrease) internal updateGhosts asAdmin {
        IBaseVault vault = IBaseVault(_getVault());
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;
        uint16 centrifugeId = assetId.centrifugeId();

        (, uint64 nonce) = holdings.snapshot(poolId, scId, centrifugeId);

        hubHandler.updateAssets(centrifugeId, poolId, scId, assetId, amount, isIncrease, true, nonce);
    }

    // ═══════════════════════════════════════════════════════════════
    // HELPER FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    /// @dev Helper to determine if all available epochs have been claimed
    /// @param maxClaims Number of claims to process
    /// @param maxClaimsBound Maximum claims allowed
    /// @return True if all epochs have been claimed
    function _hasClaimedAllEpochs(uint32 maxClaims, uint32 maxClaimsBound) private pure returns (bool) {
        return maxClaims == maxClaimsBound && maxClaims > 0;
    }

    /// @dev `hub_notifyDeposit` gates its claim-completeness check on `maxClaims == bound`, so pass the exact bound
    function _maxDepositClaims() internal view returns (uint32) {
        IBaseVault vault = _getVault();
        return batchRequestManager.maxDepositClaims(
            vault.poolId(),
            vault.scId(),
            CastLib.toBytes32(_getActor()),
            spokeRegistry.vaultDetails(address(vault)).assetId
        );
    }

    function _maxRedeemClaims() internal view returns (uint32) {
        IBaseVault vault = _getVault();
        return batchRequestManager.maxRedeemClaims(
            vault.poolId(),
            vault.scId(),
            CastLib.toBytes32(_getActor()),
            spokeRegistry.vaultDetails(address(vault)).assetId
        );
    }

    // ═══════════════════════════════════════════════════════════════
    // STATE CAPTURE FUNCTIONS - Before/after state tracking
    // ═══════════════════════════════════════════════════════════════

    /// @return pendingBeforeSCM Pending deposit amount in ShareClassManager
    /// @return pendingBeforeARM Pending deposit amount in AsyncRequestManager
    /// @return maxMintBefore Maximum mint capacity before claim
    function _captureDepositStateBefore(bytes32 investor)
        private
        view
        returns (uint128 pendingBeforeSCM, uint128 pendingBeforeARM, uint256 maxMintBefore)
    {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        (pendingBeforeSCM,) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);
        (,,,, pendingBeforeARM,,,,,) = asyncRequestManager.investments(vault, _getActor());
        maxMintBefore = asyncRequestManager.maxMint(vault, _getActor());
    }

    /// @dev Captures cancellation state before notifyDeposit call
    /// @param poolId Pool identifier
    /// @param scId Share class identifier
    /// @param assetId Asset identifier
    /// @param investor Investor address as bytes32
    /// @param maxClaims Number of claims to process
    /// @return cancelledAssetAmount Cancelled amount if applicable, else 0
    function _captureDepositCancellationState(
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        bytes32 investor,
        uint32 maxClaims
    ) private view returns (uint128 cancelledAssetAmount) {
        (bool isCancelling, uint128 queuedAmount) =
            batchRequestManager.queuedDepositRequest(poolId, scId, assetId, investor);

        if (!isCancelling) return 0;

        (uint128 pending, uint32 lastUpdate) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);

        uint32 nowEpoch = batchRequestManager.nowDepositEpoch(poolId, scId, assetId);

        // Check if claiming to last epoch
        if (lastUpdate + maxClaims >= nowEpoch) {
            cancelledAssetAmount = pending + queuedAmount;
        }
    }

    /// @dev Captures cancellation state before notifyRedeem call
    /// @param poolId Pool identifier
    /// @param scId Share class identifier
    /// @param assetId Asset identifier
    /// @param investor Investor address as bytes32
    /// @param maxClaims Number of claims to process
    /// @return cancelledShareAmount Cancelled amount if applicable, else 0
    function _captureRedeemCancellationState(
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        bytes32 investor,
        uint32 maxClaims
    ) private view returns (uint128 cancelledShareAmount) {
        (bool isCancelling, uint128 queuedAmount) =
            batchRequestManager.queuedRedeemRequest(poolId, scId, assetId, investor);

        if (!isCancelling) return 0;

        (uint128 pending, uint32 lastUpdate) = batchRequestManager.redeemRequest(poolId, scId, assetId, investor);

        uint32 nowEpoch = batchRequestManager.nowRedeemEpoch(poolId, scId, assetId);

        // Check if claiming to last epoch
        if (lastUpdate + maxClaims >= nowEpoch) {
            cancelledShareAmount = pending + queuedAmount;
        }
    }

    // ═══════════════════════════════════════════════════════════════
    // GHOST VARIABLE UPDATES - Tracking for invariant properties
    // ═══════════════════════════════════════════════════════════════

    /// @dev Updates all ghost variables after deposit claim
    /// @param totalPayoutShareAmount Total shares paid out from claim
    /// @param totalPaymentAssetAmount Total assets used for payment
    /// @param cancelledAssetAmount Amount of assets cancelled
    function _updateDepositGhostVariables(
        uint128 totalPayoutShareAmount,
        uint128 totalPaymentAssetAmount,
        uint128 cancelledAssetAmount
    ) private {
        IBaseVault vault = _getVault();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;
        ShareClassId scId = vault.scId();
        address actor = _getActor();

        sumOfClaimedDeposits[vault.share()] += totalPayoutShareAmount;
        userDepositProcessed[scId][assetId][actor] += totalPaymentAssetAmount;
        userCancelledDeposits[scId][assetId][actor] += cancelledAssetAmount;

        // The notify is what turns hub issuance into a spoke-side `maxMint`, so it retires that much of the
        // reserve `balanceSheet_withdrawShares_clamped` holds for not-yet-notified issuance. Floored at zero
        // because per-investor payouts round down, leaving dust that no claim will ever retire.
        PoolId poolId = vault.poolId();
        uint256 unnotified = issuedHubShares[poolId][scId][assetId];
        issuedHubShares[poolId][scId][assetId] =
            unnotified > totalPayoutShareAmount ? unnotified - totalPayoutShareAmount : 0;
    }

    // ═══════════════════════════════════════════════════════════════
    // VALIDATION FUNCTIONS - Assertion checks
    // ═══════════════════════════════════════════════════════════════

    /// @dev Validates deposit claim completion when all epochs are claimed
    /// @param params The pre-claim snapshot captured by `hub_notifyDeposit`
    /// @param totalPaymentAssetAmount Total assets used for payment
    function _validateDepositClaimComplete(NotifyDepositParams memory params, uint128 totalPaymentAssetAmount) private {
        _validateDepositEpochUpdate(params.investor, params.pendingBeforeSCM == totalPaymentAssetAmount);
        _validateNoCancellationQueued(params.investor, params.isCancellingBefore);
        _validateDepositPendingDelta(
            params.investor, params.pendingBeforeSCM, params.queuedDepositAmountBefore, totalPaymentAssetAmount
        );
        _validateMaxMintDecrease(params.maxMintBefore, totalPaymentAssetAmount);
    }

    /// @dev Validates that deposit epoch update occurred correctly
    /// @param investor The investor's address as bytes32
    /// @param pendingExhausted Whether the claims consumed the investor's whole pending amount
    /// @dev `maxDepositClaims` counts epochs up to the *issue* epoch and the claim loop walks one per iteration, so
    ///      it lands on `nowIssueEpoch`. Only exhausting pending short-circuits `lastUpdate` to `nowDepositEpoch`.
    ///      The two coincide until an `approveDeposits` advances the deposit epoch without a matching `issueShares`,
    ///      after which stopping short is correct. Branching keeps an assertion live in both cases, where gating on
    ///      `issue == deposit` would drop it for the whole unissued-epoch state space.
    function _validateDepositEpochUpdate(bytes32 investor, bool pendingExhausted) private {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        (, uint32 lastUpdate) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);
        (uint32 depositEpochId, uint32 issueEpochId,,) = batchRequestManager.epochId(poolId, scId, assetId);

        if (pendingExhausted) {
            eq(lastUpdate, depositEpochId + 1, "lastUpdate != nowDepositEpoch");
        } else {
            eq(lastUpdate, issueEpochId + 1, "lastUpdate != nowIssueEpoch");
        }
    }

    /// @dev Validates no cancellation is queued after claiming
    /// @param investor The investor's address as bytes32
    /// @dev `_postClaimUpdateQueued` — the only thing that clears a queued cancellation — runs solely when the claim
    ///      walked all the way to `nowDepositEpoch`. Same premise as `_validateDepositEpochUpdate`: an
    ///      `approveDeposits` without a matching `issueShares` leaves the claim short of that, and the queued
    ///      cancellation then survives it legitimately. Assert it was consumed only when the claim got there, and
    ///      that it was left untouched otherwise, so neither case goes unasserted.
    function _validateNoCancellationQueued(bytes32 investor, bool isCancellingBefore) private {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        (, uint32 lastUpdate) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);
        (bool isCancellingAfter,) = batchRequestManager.queuedDepositRequest(poolId, scId, assetId, investor);

        if (lastUpdate == batchRequestManager.nowDepositEpoch(poolId, scId, assetId)) {
            t(!isCancellingAfter, "queued cancellation post claiming should not be possible");
        } else {
            t(isCancellingAfter == isCancellingBefore, "queued cancellation changed without the claim consuming it");
        }
    }

    /// @dev Validates pending deposit amount delta
    /// @param investor The investor's address as bytes32
    /// @param pendingBeforeSCM Pending amount before claim
    /// @param totalPaymentAssetAmount Total assets used for payment
    /// @dev Validates pending deposit amount delta accounting for queued deposits.
    /// After claim, BatchRequestManager._postClaimUpdateQueued adds queued.amount back to pending,
    /// so the observed delta is: paymentAmount - queuedAmount (net decrease).
    /// The invariant: pendingDelta + queuedDepositAmountBefore >= totalPaymentAssetAmount
    function _validateDepositPendingDelta(
        bytes32 investor,
        uint128 pendingBeforeSCM,
        uint128 queuedDepositAmountBefore,
        uint128 totalPaymentAssetAmount
    ) private {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        (uint128 pendingAfterSCM,) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);

        uint128 pendingDelta = pendingBeforeSCM >= pendingAfterSCM ? pendingBeforeSCM - pendingAfterSCM : 0;

        // _claimDeposit decreases pending by paymentAmount, then _postClaimUpdateQueued
        // adds back queuedAmount. So: pendingDelta = paymentAmount - queuedAmount
        // Therefore: pendingDelta + queuedAmount >= paymentAmount
        gte(
            uint256(pendingDelta) + uint256(queuedDepositAmountBefore),
            totalPaymentAssetAmount,
            "pending delta + queued deposit should be >= payment asset amount"
        );
    }

    /// @dev Validates maxMint decrease after claiming
    /// @param maxMintBefore Maximum mint capacity before claim
    /// @param totalPaymentAssetAmount Total assets used for payment
    function _validateMaxMintDecrease(uint256 maxMintBefore, uint128 totalPaymentAssetAmount) private {
        IBaseVault vault = _getVault();
        address actor = _getActor();

        uint256 maxMintAfter = asyncRequestManager.maxMint(vault, actor);
        uint256 expectedMaxMint = maxMintBefore >= totalPaymentAssetAmount ? maxMintBefore - totalPaymentAssetAmount : 0;

        gte(maxMintAfter, expectedMaxMint, "maxMint should decrease by at most the payment asset amount after claiming");
    }

    // ═══════════════════════════════════════════════════════════════
    // EXECUTION HELPERS - Core logic for notify operations
    // ═══════════════════════════════════════════════════════════════

    /// @dev Updates all ghost variables after redeem claim
    /// @param investorClaimableBefore Claimable amount before claim
    /// @param investorClaimableAfter Claimable amount after claim
    /// @param paymentShareAmount Total shares used for payment
    /// @param cancelledShareAmount Amount of shares cancelled
    /// @param payoutAssetAmount Total assets paid out by the fulfilled redemption (asset-denominated payout)
    function _updateRedeemGhostVariables(
        uint256 investorClaimableBefore,
        uint256 investorClaimableAfter,
        uint128 paymentShareAmount,
        uint128 cancelledShareAmount,
        uint128 payoutAssetAmount
    ) private {
        IBaseVault vault = _getVault();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;
        ShareClassId scId = vault.scId();
        address actor = _getActor();

        if (investorClaimableAfter >= investorClaimableBefore) {
            sumOfWithdrawable[vault.asset()] += (investorClaimableAfter - investorClaimableBefore);
        }

        userRedemptionsProcessed[scId][assetId][actor] += paymentShareAmount;

        userRedemptionsProcessedAssets[scId][assetId][actor] += payoutAssetAmount;

        userCancelledRedeems[scId][assetId][actor] += cancelledShareAmount;
    }
}
