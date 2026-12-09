// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// Recon Deps

import {D18} from "../../../../src/misc/types/D18.sol";
import {CastLib} from "../../../../src/misc/libraries/CastLib.sol";
import {MathLib} from "../../../../src/misc/libraries/MathLib.sol";

import {PoolId} from "../../../../src/core/types/PoolId.sol";
import {AssetId} from "../../../../src/core/types/AssetId.sol";
import {AccountId} from "../../../../src/core/types/AccountId.sol";
import {PricingLib} from "../../../../src/core/libraries/PricingLib.sol";
import {ShareClassId} from "../../../../src/core/types/ShareClassId.sol";
import {IValuation} from "../../../../src/core/hub/interfaces/IValuation.sol";
import {JournalEntry} from "../../../../src/core/hub/interfaces/IAccounting.sol";

import {BatchRequestManagerCallLib} from "../../../vaults/utils/BatchRequestManagerCallLib.sol";

import {IBaseVault} from "../../../../src/vaults/interfaces/IBaseVault.sol";
import {ISyncManager} from "../../../../src/vaults/interfaces/IVaultManagers.sol";

import {OpType} from "../BeforeAfter.sol";
import {Helpers} from "../utils/Helpers.sol";
import {MockERC20} from "@recon/MockERC20.sol";
import {Properties} from "../properties/Properties.sol";
import {MAX_MESSAGE_COST} from "../../../utils/GasConstants.sol";
import {BaseTargetFunctions} from "@chimera/BaseTargetFunctions.sol";
import {IShareToken} from "../../../../src/token/interfaces/IShareToken.sol";

// Dependencies

// Test Utils

/// @dev Admin functions called by the admin actor
/// @dev These explicitly clamp the investor to always be one of the actors
abstract contract AdminTargets is BaseTargetFunctions, Properties {
    using CastLib for *;

    /// CUSTOM TARGET FUNCTIONS - Add your own target functions here ///

    /// @dev Helper to calculate issued shares to avoid stack depth issues
    function _calculateIssuedShares(
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        uint32 nowIssueEpochId,
        uint128 navPerShare
    ) private view returns (uint128) {
        // First, just get the approved asset amount and price
        (,
            // approvedPoolAmount
            uint128 approvedAssetAmount, // pendingAssetAmount
            ,
            D18 pricePoolPerAsset, // pricePoolPerShare
            // issuedAt
            ,
        ) = batchRequestManager.epochInvestAmounts(poolId, scId, assetId, nowIssueEpochId);

        if (navPerShare == 0 || !pricePoolPerAsset.isNotZero()) {
            return 0;
        }

        // Calculate in separate step to avoid stack depth
        return PricingLib.assetToShareAmount(
            approvedAssetAmount,
            hubRegistry.decimals(assetId),
            hubRegistry.decimals(poolId),
            pricePoolPerAsset,
            D18.wrap(navPerShare),
            MathLib.Rounding.Down
        );
    }

    /// @dev Helper to calculate revoked shares to avoid stack depth issues
    function _calculateRevokedShares(PoolId poolId, ShareClassId scId, AssetId payoutAssetId, uint32 nowRevokeEpochId)
        private
        view
        returns (uint128)
    {
        (uint128 approvedShareAmount,,,,,) =
            batchRequestManager.epochRedeemAmounts(poolId, scId, payoutAssetId, nowRevokeEpochId);

        // Return the approved share amount which represents the revoked shares
        return approvedShareAmount;
    }

    /// === SyncManager === ///
    // NOTE: Disabled — MockValuation and IdentityValuation implement IValuation (getPrice/getQuote)
    // but NOT ISyncDepositValuation (pricePoolPerShare). SyncManager.pricePoolPerShare() calls
    // valuation_.pricePoolPerShare() when a non-zero valuation is set, causing a revert on any
    // downstream view function (maxDeposit, maxMint, convertToShares, etc.).
    // To re-enable: create a mock implementing ISyncDepositValuation, or use the real OracleValuation.
    // function syncManager_setValuation(bool isIdentityValuation) public updateGhosts {
    //     PoolId poolId = _getPool();
    //     ShareClassId scId = _getShareClassId();
    //     address valuation = isIdentityValuation ? address(identityValuation) : address(transientValuation);
    //     syncManager.setValuation(poolId, scId, valuation);
    // }

    /// @dev The hub's `MaxReserve` trusted call, the only way `maxReserve` moves after a sync vault is deployed with
    ///      `uint128.max`. Bounded by twice what the reserve could hold after the actor's next deposit, so caps below,
    ///      at and above the current reserve are all reachable.
    function syncManager_trustedCall_maxReserve_clamped(uint128 maxReserve) public {
        IBaseVault vault = _getVault();
        uint256 reachable = spoke.availableBalanceOf(vault.poolId(), vault.scId(), vault.asset(), 0)
            + MockERC20(vault.asset()).balanceOf(_getActor());
        syncManager_trustedCall_maxReserve(uint128(uint256(maxReserve) % (2 * reachable + 1)));
    }

    function syncManager_trustedCall_maxReserve(uint128 maxReserve)
        internal
        updateGhostsWithType(OpType.ADMIN)
        asAdmin
    {
        IBaseVault vault = _getVault();
        syncManager.fromHub(
            vault.poolId(),
            abi.encode(
                vault.scId().raw(),
                uint8(ISyncManager.TrustedCall.MaxReserve),
                spokeRegistry.vaultDetails(address(vault)).assetId.raw(),
                maxReserve
            )
        );
    }

    // === Hub === ///
    function hub_addShareClass(uint256 salt) public updateGhosts {
        PoolId poolId = _getPool();
        string memory name = "Test ShareClass";
        string memory symbol = "TSC";

        // Salt must have poolId as first 8 bytes (new validation on main)
        bytes32 prefixedSalt = bytes32(uint256(poolId.raw()) << 192) | bytes32(salt & type(uint192).max);
        hub.addShareClass(poolId, name, symbol, prefixedSalt);
    }

    /// @dev Async approve epoch price must use the same source as the sync deposit path (live spoke pricePoolPerAsset)
    function _livePricePoolPerAsset(PoolId poolId, ShareClassId scId, AssetId assetId) internal view returns (D18) {
        try spokeRegistry.pricePoolPerAsset(poolId, scId, assetId, true) returns (D18 price) {
            return price.isZero() ? D18.wrap(1e18) : price;
        } catch {
            return D18.wrap(1e18);
        }
    }

    function hub_approveDeposits(uint32 nowDepositEpochId, uint128 maxApproval) public updateGhosts {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        AssetId paymentAssetId = _getAssetId();
        uint128 pendingDepositBefore = batchRequestManager.pendingDeposit(poolId, scId, paymentAssetId);

        batchRequestManager.fromHub{value: MAX_MESSAGE_COST}(
            poolId,
            BatchRequestManagerCallLib.approveDeposits(
                scId,
                paymentAssetId,
                nowDepositEpochId,
                maxApproval,
                _livePricePoolPerAsset(poolId, scId, paymentAssetId),
                address(this)
            )
        );

        uint128 pendingDepositAfter = batchRequestManager.pendingDeposit(poolId, scId, paymentAssetId);
        uint128 approvedAssetAmount = pendingDepositBefore - pendingDepositAfter;
        approvedDeposits[scId][paymentAssetId] += approvedAssetAmount;
    }

    function hub_approveRedeems(uint32 nowRedeemEpochId, uint128 maxApproval) public updateGhosts {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId payoutAssetId = _getAssetId();
        uint128 pendingRedeemBefore = batchRequestManager.pendingRedeem(poolId, scId, payoutAssetId);

        // approveRedeems sends no message and rejects value, so it must be called without value.
        batchRequestManager.fromHub(
            poolId,
            BatchRequestManagerCallLib.approveRedeems(
                scId, payoutAssetId, nowRedeemEpochId, maxApproval, _livePricePoolPerAsset(poolId, scId, payoutAssetId)
            )
        );

        uint128 pendingRedeemAfter = batchRequestManager.pendingRedeem(poolId, scId, payoutAssetId);
        uint128 approvedAssetAmount = pendingRedeemBefore - pendingRedeemAfter;
        approvedRedemptions[scId][payoutAssetId] += approvedAssetAmount;
    }

    function hub_approveDeposits_clamped(uint32 nowDepositEpochId, uint128 maxApproval) public {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = _getAssetId();

        nowDepositEpochId = batchRequestManager.nowDepositEpoch(poolId, scId, assetId);
        uint128 pending = batchRequestManager.pendingDeposit(poolId, scId, assetId);
        maxApproval = uint128(between(maxApproval, 0, pending));

        hub_approveDeposits(nowDepositEpochId, maxApproval);
    }

    function hub_approveRedeems_clamped(uint32 nowRedeemEpochId, uint128 maxApproval) public {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = _getAssetId();

        // Clamp epochId to current redeem epoch
        nowRedeemEpochId = batchRequestManager.nowRedeemEpoch(poolId, scId, assetId);
        // Clamp maxApproval to pending redeem amount (+1 for modulo exploration)
        uint128 pending = batchRequestManager.pendingRedeem(poolId, scId, assetId);
        maxApproval = uint128(between(maxApproval, 0, pending));

        hub_approveRedeems(nowRedeemEpochId, maxApproval);
    }

    function hub_createAccount(uint32 accountAsInt, bool isDebitNormal) public updateGhosts {
        PoolId poolId = _getPool();
        AccountId account = AccountId.wrap(accountAsInt);

        hub.createAccount(poolId, account, isDebitNormal);

        createdAccountIds.push(account);
    }

    function hub_initializeHolding(
        IValuation valuation,
        uint32 assetAccountAsUint,
        uint32 equityAccountAsUint,
        uint32 lossAccountAsUint,
        uint32 gainAccountAsUint
    ) public updateGhosts {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        AssetId assetId = _getAssetId();

        AccountId[4] memory accounts;
        accounts[0] = AccountId.wrap(assetAccountAsUint);
        accounts[1] = AccountId.wrap(equityAccountAsUint);
        accounts[2] = AccountId.wrap(gainAccountAsUint);
        accounts[3] = AccountId.wrap(lossAccountAsUint);

        hub.initializeHolding(poolId, scId, assetId, valuation, accounts);
    }

    function hub_initializeHolding_clamped(
        bool isIdentityValuation,
        uint8 assetAccountEntropy,
        uint8 equityAccountEntropy,
        uint8 lossAccountEntropy,
        uint8 gainAccountEntropy
    ) public {
        IValuation valuation = isIdentityValuation
            ? IValuation(address(identityValuation))
            : IValuation(address(transientValuation));
        AccountId assetAccount = Helpers.getRandomAccountId(createdAccountIds, assetAccountEntropy);
        AccountId equityAccount =
            Helpers.getDistinctAccountId(createdAccountIds, assetAccountEntropy, equityAccountEntropy);
        AccountId lossAccount = Helpers.getDistinctAccountId(createdAccountIds, assetAccountEntropy, lossAccountEntropy);
        AccountId gainAccount = Helpers.getDistinctAccountId(createdAccountIds, assetAccountEntropy, gainAccountEntropy);

        hub_initializeHolding(
            valuation,
            uint32(assetAccount.raw()),
            uint32(equityAccount.raw()),
            uint32(lossAccount.raw()),
            uint32(gainAccount.raw())
        );
    }

    function hub_initializeLiability(IValuation valuation, uint32 expenseAccountAsUint, uint32 liabilityAccountAsUint)
        public
        updateGhosts
    {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        AssetId assetId = _getAssetId();

        AccountId liabilityAccount = AccountId.wrap(liabilityAccountAsUint);
        AccountId[4] memory accounts;
        accounts[0] = AccountId.wrap(expenseAccountAsUint);
        accounts[1] = liabilityAccount;
        accounts[2] = liabilityAccount;
        accounts[3] = liabilityAccount;

        hub.initializeHolding(poolId, scId, assetId, valuation, accounts);
    }

    function hub_initializeLiability_clamped(
        bool isIdentityValuation,
        uint8 expenseAccountEntropy,
        uint8 liabilityAccountEntropy
    ) public {
        IValuation valuation = isIdentityValuation
            ? IValuation(address(identityValuation))
            : IValuation(address(transientValuation));
        AccountId expenseAccount = Helpers.getRandomAccountId(createdAccountIds, expenseAccountEntropy);
        AccountId liabilityAccount =
            Helpers.getDistinctAccountId(createdAccountIds, expenseAccountEntropy, liabilityAccountEntropy);

        hub_initializeLiability(valuation, uint32(expenseAccount.raw()), uint32(liabilityAccount.raw()));
    }

    /// @dev Property: After FM performs approveDeposits and issueShares with non-zero navPerShare, the total issuance
    /// totalIssuance[..] is increased
    // TODO: Refactor this property to work with new issuance update logic
    function hub_issueShares(uint32 nowIssueEpochId, uint128 navPerShare) public updateGhostsWithType(OpType.ADD) {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        AssetId assetId = _getAssetId();

        address shareToken = address(spokeRegistry.shareToken(poolId, scId));
        uint256 escrowSharesBefore = IShareToken(shareToken).balanceOf(_getPoolEscrowAddress());

        batchRequestManager.fromHub{value: MAX_MESSAGE_COST}(
            poolId,
            BatchRequestManagerCallLib.issueShares(
                scId, assetId, nowIssueEpochId, D18.wrap(navPerShare), SHARE_HOOK_GAS, _getActor()
            )
        );

        // Calculate issued amount in separate function to avoid stack depth
        uint128 issuedShareAmount = _calculateIssuedShares(poolId, scId, assetId, nowIssueEpochId, navPerShare);

        uint256 escrowSharesAfter = IShareToken(shareToken).balanceOf(_getPoolEscrowAddress());

        uint256 escrowShareDelta = escrowSharesAfter - escrowSharesBefore;
        sumOfFulfilledDeposits[shareToken] += escrowShareDelta;
        issuedHubShares[poolId][scId][assetId] += issuedShareAmount;

        // The mint that lands in the escrow must be the issuance the hub computed for the epoch. Measured against
        // computed, so it catches the message round-trip delivering something other than the epoch accounting.
        eq(escrowShareDelta, issuedShareAmount, "hub_issueShares: escrow mint differs from the epoch issuance");

        // Update ghost variables for share queue tracking
        bytes32 shareKey = keccak256(abi.encode(poolId, scId));
        ghost_totalIssued[shareKey] += issuedShareAmount;
        ghost_netSharePosition[shareKey] += int256(uint256(issuedShareAmount));

        // Check for share queue flip
        (uint128 deltaAfter, bool isPositiveAfter,,) = snapshotQueue.queuedShares(poolId, scId);
        bytes32 key = _poolShareKey(poolId, scId);
        uint128 deltaBefore = before_shareQueueDelta[key];
        bool isPositiveBefore = before_shareQueueIsPositive[key];

        if ((isPositiveBefore != isPositiveAfter) && (deltaBefore != 0 || deltaAfter != 0)) {
            ghost_flipCount[shareKey]++;
        }

        // TODO: Refactor this to work with new issuance update logic
        // if(navPerShare > 0) {
        //     gt(totalIssuanceAfter, totalIssuanceBefore, "total issuance is not increased after issueShares");
        // }
    }

    function hub_issueShares_clamped(uint32 nowIssueEpochId, uint128 navPerShare) public {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = _getAssetId();

        // Clamp epochId to current issue epoch
        nowIssueEpochId = batchRequestManager.nowIssueEpoch(poolId, scId, assetId);
        navPerShare = _clampToPriceBand(navPerShare);

        hub_issueShares(nowIssueEpochId, navPerShare);
    }

    function hub_notifyPool(uint16 centrifugeId) public updateGhosts {
        PoolId poolId = _getPool();
        hub.notifyPool{value: MAX_MESSAGE_COST}(poolId, centrifugeId, _getActor());
    }

    function hub_notifyPool_clamped() public {
        hub_notifyPool(CENTRIFUGE_CHAIN_ID);
    }

    function hub_notifyShareClass(uint16 centrifugeId) public updateGhosts {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        hub.notifyShareClass{value: MAX_MESSAGE_COST}(
            poolId, scId, centrifugeId, bytes32(bytes20(address(shareTokenRegistrar))), "", 0, _getActor()
        );
    }

    function hub_notifyShareClass_clamped() public {
        hub_notifyShareClass(CENTRIFUGE_CHAIN_ID);
    }

    function hub_notifySharePrice(uint16 centrifugeId) public updateGhostsWithType(OpType.UPDATE) {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        hub.notifySharePrice{value: MAX_MESSAGE_COST}(poolId, scId, centrifugeId, _getActor());
    }

    function hub_notifySharePrice_clamped() public {
        hub_notifySharePrice(CENTRIFUGE_CHAIN_ID);
    }

    function hub_notifyAssetPrice() public updateGhostsWithType(OpType.ADMIN) {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        AssetId assetId = _getAssetId();
        hub.notifyAssetPrice{value: MAX_MESSAGE_COST}(poolId, scId, assetId, _getActor());
    }

    /// @dev Property: After FM performs approveRedeems and revokeShares with non-zero navPerShare, the total issuance
    /// totalIssuance[..] is decreased
    // TODO: Refactor this property to work with new issuance update logic
    function hub_revokeShares(uint32 nowRevokeEpochId, uint128 navPerShare) public updateGhostsWithType(OpType.REMOVE) {
        navPerShare = _clampToPriceBand(navPerShare);

        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId payoutAssetId = _getAssetId();

        batchRequestManager.fromHub{value: MAX_MESSAGE_COST}(
            poolId,
            BatchRequestManagerCallLib.revokeShares(
                scId, payoutAssetId, nowRevokeEpochId, D18.wrap(navPerShare), SHARE_HOOK_GAS, _getActor()
            )
        );

        // Get and process epoch data in separate function to avoid stack depth
        uint128 revokedShareAmount = _calculateRevokedShares(poolId, scId, payoutAssetId, nowRevokeEpochId);

        // Update ghost variables for share queue tracking
        bytes32 shareKey = keccak256(abi.encode(poolId, scId));
        ghost_totalRevoked[shareKey] += revokedShareAmount;
        ghost_netSharePosition[shareKey] -= int256(uint256(revokedShareAmount));

        // Check for share queue flip
        (uint128 deltaAfter, bool isPositiveAfter,,) = snapshotQueue.queuedShares(poolId, scId);
        bytes32 key = _poolShareKey(poolId, scId);
        uint128 deltaBefore = before_shareQueueDelta[key];
        bool isPositiveBefore = before_shareQueueIsPositive[key];

        if ((isPositiveBefore != isPositiveAfter) && (deltaBefore != 0 || deltaAfter != 0)) {
            ghost_flipCount[shareKey]++;
        }

        // if(navPerShare > 0) {
        //     lt(totalIssuanceAfter, totalIssuanceBefore, "total issuance is not decreased after revokeShares");
        // }
    }

    function hub_setAccountMetadata(uint32 accountAsInt, uint256 metadataAsUint) public updateGhosts {
        PoolId poolId = _getPool();
        AccountId account = AccountId.wrap(accountAsInt);
        bytes memory metadata = abi.encodePacked(metadataAsUint);
        hub.setAccountMetadata(poolId, account, metadata);
    }

    // NOTE: removed because it introduces too many false positives with no added benefit
    // function hub_setHoldingAccountId(
    //     uint128 assetIdAsUint,
    //     uint8 kind,
    //     uint32 accountIdAsInt
    // ) public updateGhosts {
    //     PoolId poolId = _getPool();
    //     ShareClassId scId = _getShareClassId();
    //     AssetId assetId = AssetId.wrap(assetIdAsUint);
    //     AccountId accountId = AccountId.wrap(accountIdAsInt);
    //     hub.setHoldingAccountId(poolId, scId, assetId, kind, accountId);
    // }

    // function hub_setHoldingAccountId_clamped(
    //     uint128 assetIdAsUint,
    //     uint8 kind,
    //     uint32 accountIdAsInt
    // ) public updateGhosts {
    //     PoolId poolId = _getPool();
    //     ShareClassId scId = _getShareClassId();
    //     AssetId assetId = _getAssetId();

    //     accountIdAsInt %= 5; // 4 possible accountId types in Setup
    //     AccountId accountId = AccountId.wrap(accountIdAsInt);
    //     hub.setHoldingAccountId(poolId, scId, assetId, kind, accountId);
    // }

    function hub_setPoolMetadata(uint256 metadataAsUint) public updateGhosts {
        PoolId poolId = _getPool();
        bytes memory metadata = abi.encodePacked(metadataAsUint);
        hub.setPoolMetadata(poolId, metadata);
    }

    // NOTE: removed because introduces false positives; it's an admin action that can be assumed to be called very infrequently
    // function hub_updateHoldingValuation(
    //     uint128 assetIdAsUint,
    //     IValuation valuation
    // ) public updateGhosts {
    //     PoolId poolId = _getPool();
    //     ShareClassId scId = _getShareClassId();
    //     AssetId assetId = AssetId.wrap(assetIdAsUint);
    //     hub.updateHoldingValuation(poolId, scId, assetId, valuation);
    // }

    // function hub_updateHoldingValuation_clamped(
    //     bool isIdentityValuation
    // ) public {
    //     AssetId assetId = _getAssetId();
    //     IValuation valuation = isIdentityValuation
    //         ? IValuation(address(identityValuation))
    //         : IValuation(address(transientValuation));
    //     hub_updateHoldingValuation(assetId.raw(), valuation);
    // }

    function hub_updateRestriction(uint16 chainId, uint256 payloadAsUint) public updateGhosts {
        PoolId poolId = _getPool();
        ShareClassId scId = _getShareClassId();
        bytes memory payload = abi.encodePacked(payloadAsUint);
        hub.updateRestriction{value: MAX_MESSAGE_COST}(poolId, scId, chainId, payload, 0, _getActor());
    }

    function hub_updateRestriction_clamped(uint256 payloadAsUint) public {
        hub_updateRestriction(CENTRIFUGE_CHAIN_ID, payloadAsUint);
    }

    function hub_updateSharePrice(
        uint64,
        /* poolIdAsUint */
        uint128,
        /* scIdAsUint */
        uint128 navPoolPerShare
    )
        internal
        updateGhosts
    {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();

        hub.updateSharePrice{value: MAX_MESSAGE_COST}(poolId, scId, D18.wrap(navPoolPerShare), uint64(block.timestamp));
    }

    function hub_forceCancelDepositRequest() public updateGhosts {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        bytes32 investor = _getActor().toBytes32();
        AssetId depositAssetId = _getAssetId();

        batchRequestManager.fromHub{value: MAX_MESSAGE_COST}(
            poolId, BatchRequestManagerCallLib.forceCancelDepositRequest(scId, investor, depositAssetId, _getActor())
        );
    }

    function hub_forceCancelRedeemRequest() public updateGhosts {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        bytes32 investor = _getActor().toBytes32();
        AssetId payoutAssetId = _getAssetId();

        batchRequestManager.fromHub{value: MAX_MESSAGE_COST}(
            poolId, BatchRequestManagerCallLib.forceCancelRedeemRequest(scId, investor, payoutAssetId, _getActor())
        );
    }

    function hub_updateHoldingValue() public updateGhosts {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = _getAssetId();

        hub.updateHoldingValue(poolId, scId, assetId);

        eq(
            uint256(holdings.value(poolId, scId, assetId)),
            uint256(
                holdings.valuation(poolId, scId, assetId)
                    .getQuote(poolId, scId, assetId, holdings.amount(poolId, scId, assetId))
            ),
            "post-update() holding value != getQuote(amount)"
        );
    }

    function hub_updateJournal(uint64 poolId, uint8 accountToUpdate, uint128 debitAmount, uint128 creditAmount)
        public
        updateGhosts
    {
        AccountId accountId = createdAccountIds[accountToUpdate % createdAccountIds.length];
        JournalEntry[] memory debits = new JournalEntry[](1);
        debits[0] = JournalEntry({value: debitAmount, accountId: accountId});
        JournalEntry[] memory credits = new JournalEntry[](1);
        credits[0] = JournalEntry({value: creditAmount, accountId: accountId});

        hub.updateJournal(PoolId.wrap(poolId), debits, credits);
    }

    function hub_updateJournal_clamped(
        uint64,
        /* poolEntropy */
        uint64,
        /* poolEntropy */
        uint8 accountToUpdate,
        uint128 debitAmount,
        uint128 creditAmount
    ) public {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();

        hub_updateJournal(uint64(PoolId.unwrap(poolId)), accountToUpdate, debitAmount, creditAmount);
    }

    // === RestrictedTransfers === ///
    // NOTE: Basic version uses current actor; Generic version allows arbitrary user
    function restrictedTransfers_updateMemberBasic(uint64 validUntil) public asAdmin {
        fullRestrictions.updateMember(_getShareToken(), _getActor(), validUntil);
    }

    function restrictedTransfers_updateMember(address user, uint64 validUntil) public asAdmin {
        fullRestrictions.updateMember(_getShareToken(), user, validUntil);
    }

    function restrictedTransfers_freeze() public asAdmin {
        fullRestrictions.freeze(_getShareToken(), _getActor());
    }

    function restrictedTransfers_unfreeze() public asAdmin {
        fullRestrictions.unfreeze(_getShareToken(), _getActor());
    }

    /// @dev Internal: freezing an arbitrary address could freeze a share holder the harness never unfreezes
    function restrictedTransfers_freezeUser(address user) internal asAdmin {
        fullRestrictions.freeze(_getShareToken(), user);
    }

    function restrictedTransfers_freezeEndorsed_clamped(uint8 entropy) public {
        address[] memory endorsed = _getEndorsedContracts();
        restrictedTransfers_freezeUser(endorsed[entropy % endorsed.length]);
    }

    function restrictedTransfers_updateMemberEndorsed_clamped(uint8 entropy, uint64 validUntil) public {
        address[] memory endorsed = _getEndorsedContracts();
        restrictedTransfers_updateMember(
            endorsed[entropy % endorsed.length], uint64(between(validUntil, block.timestamp, type(uint64).max))
        );
    }

    /// === Hub === ///

    /// AUTO GENERATED TARGET FUNCTIONS - WARNING: DO NOT DELETE OR MODIFY THIS LINE ///
}
