// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// Recon Deps

import {CastLib} from "../../../../src/misc/libraries/CastLib.sol";

import {PoolId} from "../../../../src/core/types/PoolId.sol";
import {AssetId} from "../../../../src/core/types/AssetId.sol";
import {ShareClassId} from "../../../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../../../src/core/spoke/interfaces/IEscrow.sol";

import {IBaseVault} from "../../../../src/vaults/interfaces/IBaseVault.sol";
import {IAsyncVault} from "../../../../src/vaults/interfaces/IAsyncVault.sol";

import {console2} from "forge-std/console2.sol";

import {vm} from "@chimera/Hevm.sol";
import {Panic} from "@recon/Panic.sol";
import {OpType} from "../BeforeAfter.sol";
import {Helpers} from "../utils/Helpers.sol";
import {MockERC20} from "@recon/MockERC20.sol";
import {Properties} from "../properties/Properties.sol";
import {BaseTargetFunctions} from "@chimera/BaseTargetFunctions.sol";
import {IShareToken} from "../../../../src/token/interfaces/IShareToken.sol";

// Dependencies

// Test Utils

/**
 * A collection of handlers that interact with the Liquidity Pool
 * NOTE: The following external functions have been skipped
 * - requestDepositWithPermit
 * - vault_emitDepositClaimable
 * - vault_emitRedeemClaimable
 * - vault_file
 */
abstract contract VaultTargets is BaseTargetFunctions, Properties {
    using CastLib for *;

    // === REQUEST === //
    /// @dev Property: _updateDepositRequest should never revert due to underflow
    function vault_requestDeposit(uint256 assets, uint256 toEntropy)
        public
        updateGhostsWithType(OpType.REQUEST_DEPOSIT)
    {
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();

        _captureShareQueueState(poolId, scId);

        assets = between(assets, 0, _getTokenAndBalanceForVault());
        address to = _getRandomActor(toEntropy);

        vm.prank(_getActor());
        MockERC20(vault.asset()).approve(address(vault), assets);

        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        (uint128 prevDeposits, uint128 prevWithdrawals) = snapshotQueue.queuedAssets(poolId, scId, assetId);

        // NOTE: external calls above so need to prank directly here
        vm.prank(_getActor());
        try IAsyncVault(address(vault)).requestDeposit(assets, to, _getActor()) {
            _handleRequestDepositSuccess(vault, poolId, scId, assetId, to, assets, prevDeposits, prevWithdrawals);
        } catch (bytes memory reason) {
            _handleRequestDepositFailure(poolId, scId, assetId, to, assets, reason);
        }
    }

    function _handleRequestDepositSuccess(
        IBaseVault vault,
        PoolId,
        /* poolId */
        ShareClassId scId,
        AssetId assetId,
        address to,
        uint256 assets,
        uint128,
        /* prevDeposits */
        uint128 /* prevWithdrawals */
    ) private {
        // ghost tracking
        ghost_lastDepositRequestController = to;
        userRequestDeposited[scId][assetId][to] += assets;
        sumOfDepositRequests[vault.asset()] += assets;
        requestDepositAssets[to][vault.asset()] += assets;

        // If not member
        (bool isMemberTo,) = fullRestrictions.isMember(vault.share(), to);
        if (!isMemberTo) {
            t(false, "LP-1 Must Revert");
        }

        // If to address is frozen
        if (fullRestrictions.isFrozen(vault.share(), to)) {
            t(false, "LP-2 Must Revert");
        }
    }

    function _handleRequestDepositFailure(
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        address controller,
        uint256 assets,
        bytes memory reason
    ) private {
        // precondition: only underflow is a finding, so every accumulator the request credits has to be excluded.
        bool wouldOverflow = uint256(_maxRequestDepositAccumulator(poolId, scId, assetId, controller)) + assets
            >= uint256(type(uint128).max);

        if (!wouldOverflow) {
            bool arithmeticRevert = checkError(reason, Panic.arithmeticPanic);
            t(!arithmeticRevert, "depositRequest reverts with arithmetic panic");
        }

        // revert like it normally would if no properties break for proper shrinking
        // this make testing global properties not require a check for the call succeeding
        require(false);
    }

    /// @dev Largest `uint128` accumulator that `requestDeposit` credits, in call order:
    ///      `AsyncInvestmentState.pendingDepositRequest`, then the batch manager's `UserOrder.pending` /
    ///      `QueuedOrder.amount` (mutually exclusive) and `pendingDeposit`, then `PoolEscrow.Holding.{total,
    ///      reserved}` and both legs of `AssetQueueAmount`. Enumerated from the source: growing this from campaign
    ///      evidence instead re-litigates the same fix once per missing leg. `PoolEscrow.reservedBy` is omitted
    ///      deliberately — `Holding.reserved` is the sum over its keys, so it saturates no later.
    ///      `ShareQueueAmount.queuedAssetCounter` is a `uint32` bumped only while both asset legs are zero.
    function _maxRequestDepositAccumulator(PoolId poolId, ShareClassId scId, AssetId assetId, address controller)
        internal
        view
        returns (uint128 max_)
    {
        IBaseVault vault = _getVault();
        bytes32 investor = controller.toBytes32();

        max_ = uint128(asyncRequestManager.pendingDepositRequest(vault, controller));
        max_ = _maxUint128(max_, batchRequestManager.pendingDeposit(poolId, scId, assetId));

        (uint128 userPending,) = batchRequestManager.depositRequest(poolId, scId, assetId, investor);
        max_ = _maxUint128(max_, userPending);

        (, uint128 queuedAmount) = batchRequestManager.queuedDepositRequest(poolId, scId, assetId, investor);
        max_ = _maxUint128(max_, queuedAmount);

        (uint128 escrowTotal, uint128 escrowReserved) =
            IEscrow(_getPoolEscrowForVault(vault)).holding(scId, vault.asset(), 0);
        max_ = _maxUint128(max_, escrowTotal);
        max_ = _maxUint128(max_, escrowReserved);

        (uint128 queuedDeposits, uint128 queuedWithdrawals) = snapshotQueue.queuedAssets(poolId, scId, assetId);
        max_ = _maxUint128(max_, queuedDeposits);
        max_ = _maxUint128(max_, queuedWithdrawals);
    }

    function _maxUint128(uint128 a, uint128 b) private pure returns (uint128) {
        return a > b ? a : b;
    }

    function vault_requestDeposit_clamped(uint256 assets, uint256 toEntropy) public {
        assets = between(assets, 0, MockERC20(_getVault().asset()).balanceOf(_getActor()));

        vault_requestDeposit(assets, toEntropy);
    }

    /// @dev Property: sender or recipient can't be frozen for requested redemption
    function vault_requestRedeem(uint256 shares, uint256 toEntropy) public updateGhostsWithType(OpType.REQUEST_REDEEM) {
        _requestRedeemAs(shares, toEntropy, _getActor());
    }

    function _requestRedeemAs(uint256 shares, uint256 toEntropy, address caller) private {
        address to = _getRandomActor(toEntropy); // TODO: donation / changes
        IBaseVault vault = _getVault();
        _captureShareQueueState(vault.poolId(), vault.scId());

        vm.prank(_getActor());
        IShareToken(vault.share()).approve(address(_getVault()), shares);

        // NOTE: external calls above so need to prank directly here
        vm.prank(caller);
        try IAsyncVault(address(_getVault())).requestRedeem(shares, to, _getActor()) {
            // ghost tracking
            ghost_lastRedeemRequestController = to;
            sumOfRedeemRequests[vault.share()] += shares; // E-2
            requestRedeemShares[to][vault.share()] += shares;
            userRequestRedeemed[vault.scId()][spokeRegistry.vaultDetails(address(vault)).assetId][to] += shares;

            userRequestRedeemedAssets[
                vault.scId()
            ][spokeRegistry.vaultDetails(address(vault)).assetId][to] += vault.convertToAssets(shares);

            if (
                fullRestrictions.isFrozen(vault.share(), _getActor()) == true
                    || fullRestrictions.isFrozen(vault.share(), to) == true
            ) {
                t(false, "LP-2 Must Revert");
            }
        } catch {
            // used to still allow reverts for failing calls to be pruned in shrinking
            require(false);
        }
    }

    function vault_requestRedeem_clamped(uint256 shares, uint256 toEntropy) public {
        shares = between(shares, 0, IShareToken(_getVault().share()).balanceOf(_getActor()));
        vault_requestRedeem(shares, toEntropy);
    }

    // === CANCEL === //

    /// @dev The cancel ghosts read storage: the `claimableCancel*Request` views report 0 while the controller is
    ///      restricted, though the cancellation is still owed.
    function _storedClaimableCancelDeposit(IBaseVault vault, address controller) private view returns (uint256 assets) {
        (,,,,,, assets,,,) = asyncRequestManager.investments(vault, controller);
    }

    function _storedClaimableCancelRedeem(IBaseVault vault, address controller) private view returns (uint256 shares) {
        (,,,,,,, shares,,) = asyncRequestManager.investments(vault, controller);
    }

    /// @dev Property: after successfully calling cancelDepositRequest for an investor, their
    /// depositRequest[..].lastUpdate equals the current nowDepositEpoch
    /// @dev Property: after successfully calling cancelDepositRequest for an investor, their depositRequest[..].pending
    /// is zero
    /// @dev Property: cancelDepositRequest absolute value should never be higher than pendingDeposit (would result in
    /// underflow revert)
    function vault_cancelDepositRequest() public updateGhostsWithType(OpType.NOTIFY) {
        address controller = _getActor();
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;
        bytes32 controllerBytes = controller.toBytes32();

        _captureShareQueueState(poolId, scId);

        uint128 pendingBefore;
        uint32 lastUpdateBefore;
        uint32 depositEpochId;
        {
            (pendingBefore, lastUpdateBefore) =
                batchRequestManager.depositRequest(poolId, scId, assetId, controllerBytes);
            (depositEpochId,,,) = batchRequestManager.epochId(poolId, scId, assetId);
        }

        uint256 pendingCancelBefore = _storedClaimableCancelDeposit(vault, controller);

        // Capture escrow share balance before cancellation
        uint256 escrowSharesBefore = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));

        vm.prank(controller);
        // REQUEST_ID is always passed as 0 (unused in the function)
        try IAsyncVault(address(vault)).cancelDepositRequest(REQUEST_ID, controller) {
            _handleCancelDepositSuccess(
                vault,
                poolId,
                scId,
                assetId,
                controller,
                controllerBytes,
                pendingBefore,
                lastUpdateBefore,
                depositEpochId,
                pendingCancelBefore,
                escrowSharesBefore
            );
        } catch (bytes memory reason) {
            _handleCancelDepositFailure(poolId, scId, assetId, depositEpochId, reason);
        }
    }

    function _handleCancelDepositSuccess(
        IBaseVault vault,
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        address controller,
        bytes32 controllerBytes,
        uint128 pendingBefore,
        uint32 lastUpdateBefore,
        uint32 depositEpochId,
        uint256 pendingCancelBefore,
        uint256 escrowSharesBefore
    ) private {
        uint256 pendingCancelAfter = _storedClaimableCancelDeposit(vault, controller);

        // Capture escrow share balance after cancellation and update ghost if shares were removed
        {
            uint256 escrowSharesAfter = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));

            // If shares were removed from escrow during the cancellation, decrement sumOfFulfilledDeposits
            if (escrowSharesBefore > escrowSharesAfter) {
                sumOfFulfilledDeposits[vault.share()] -= (escrowSharesBefore - escrowSharesAfter);
            }
        }

        // update ghosts
        userCancelledDeposits[scId][assetId][controller] += (pendingCancelAfter - pendingCancelBefore);

        // precondition: if user snapshotQueue a cancellation but it doesn't get immediately executed,
        // the epochId should not change
        if (Helpers.canMutate(lastUpdateBefore, pendingBefore, depositEpochId)) {
            (uint128 pendingAfter, uint32 lastUpdateAfter) =
                batchRequestManager.depositRequest(poolId, scId, assetId, controllerBytes);
            uint32 nowDepositEpoch = batchRequestManager.nowDepositEpoch(poolId, scId, assetId);

            eq(lastUpdateAfter, nowDepositEpoch, "lastUpdate != nowDepositEpoch");
            eq(pendingAfter, 0, "pending is not zero");
        }
    }

    function _handleCancelDepositFailure(
        PoolId poolId,
        ShareClassId scId,
        AssetId assetId,
        uint32 depositEpochId,
        bytes memory reason
    ) private {
        (depositEpochId,,,) = batchRequestManager.epochId(poolId, scId, assetId);

        uint128 previousDepositApproved;
        if (depositEpochId > 0) {
            (, previousDepositApproved,,,,) =
                batchRequestManager.epochInvestAmounts(poolId, scId, assetId, depositEpochId - 1);
        }

        (, uint128 currentDepositApproved,,,,) =
            batchRequestManager.epochInvestAmounts(poolId, scId, assetId, depositEpochId);

        // we only care about arithmetic reverts in the case of 0 approvals because if there have been any
        // approvals, it's expected that user won't be able to cancel their request
        if (previousDepositApproved == 0 && currentDepositApproved == 0) {
            bool arithmeticRevert = checkError(reason, Panic.arithmeticPanic);
            t(!arithmeticRevert, "cancelDepositRequest reverts with arithmetic panic");
        }
    }

    /// @dev Property: After successfully calling cancelRedeemRequest for an investor, their
    /// redeemRequest[..].lastUpdate equals the current nowRedeemEpoch
    /// @dev Property: cancelRedeemRequest absolute value should never be higher than pendingRedeem (would result in
    /// underflow revert)
    function vault_cancelRedeemRequest() public updateGhostsWithType(OpType.CANCEL_REDEEM) {
        address controller = _getActor();
        IBaseVault vault = _getVault();
        PoolId poolId = vault.poolId();
        ShareClassId scId = vault.scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(vault)).assetId;

        _captureShareQueueState(poolId, scId);

        (uint128 pendingBefore, uint32 lastUpdateBefore) =
            batchRequestManager.redeemRequest(poolId, scId, assetId, controller.toBytes32());
        uint256 pendingCancelBefore = _storedClaimableCancelRedeem(vault, controller);

        vm.prank(controller);
        try IAsyncVault(address(_getVault())).cancelRedeemRequest(REQUEST_ID, controller) {
            (, uint32 lastUpdateAfter) =
                batchRequestManager.redeemRequest(poolId, scId, assetId, controller.toBytes32());
            (,, uint32 redeemEpochId,) = batchRequestManager.epochId(poolId, scId, assetId);
            uint256 pendingCancelAfter = _storedClaimableCancelRedeem(vault, controller);

            // update ghosts
            // cancelled pending increases since it's a queued request
            uint256 delta = pendingCancelAfter - pendingCancelBefore;
            userCancelledRedeems[scId][assetId][controller] += delta;

            uint256 nowRedeemEpoch = batchRequestManager.nowRedeemEpoch(poolId, scId, assetId);
            // precondition: if user snapshotQueue a cancellation but it doesn't get immediately executed, the epochId should
            // not change
            if (Helpers.canMutate(lastUpdateBefore, pendingBefore, redeemEpochId)) {
                eq(lastUpdateAfter, nowRedeemEpoch, "lastUpdate != nowRedeemEpoch");
            }
        } catch (bytes memory reason) {
            (, uint32 redeemEpochId,,) = batchRequestManager.epochId(poolId, scId, assetId);
            (, uint128 currentRedeemApproved,,,,) =
                batchRequestManager.epochRedeemAmounts(poolId, scId, assetId, redeemEpochId);
            uint128 previousRedeemApproved;
            if (redeemEpochId > 0) {
                // we also check the previous epoch because approvals can increment the epochId
                (, previousRedeemApproved,,,,) =
                    batchRequestManager.epochRedeemAmounts(poolId, scId, assetId, redeemEpochId - 1);
            }

            // we only care about arithmetic reverts in the case of 0 approvals because if there have been any
            // approvals, it's expected that user won't be able to cancel their request
            if (previousRedeemApproved == 0 && currentRedeemApproved == 0) {
                bool arithmeticRevert = checkError(reason, Panic.arithmeticPanic);
                t(!arithmeticRevert, "cancelRedeemRequest reverts with arithmetic panic");
            }
        }
    }

    function vault_claimCancelDepositRequest(uint256 toEntropy) public updateGhosts asActor {
        address to = _getRandomActor(toEntropy);

        uint256 assets = IAsyncVault(address(_getVault())).claimCancelDepositRequest(REQUEST_ID, to, _getActor());
        sumOfClaimedCancelledDeposits[_getVault().asset()] += assets;
    }

    function vault_claimCancelRedeemRequest(uint256 toEntropy) public updateGhosts asActor {
        address to = _getRandomActor(toEntropy);
        IBaseVault vault = _getVault();

        // Capture balances before claiming
        uint256 shareBalanceBefore = IShareToken(vault.share()).balanceOf(to);

        uint256 shares = IAsyncVault(address(_getVault())).claimCancelRedeemRequest(REQUEST_ID, to, _getActor());

        // Capture balances after claiming
        uint256 shareBalanceAfter = IShareToken(vault.share()).balanceOf(to);

        console2.log("=== VAULT CLAIM CANCEL REDEEM REQUEST ===");
        console2.log("Actor:", _getActor());
        console2.log("To:", to);
        console2.log("Shares returned:", shares);
        console2.log("Share balance before:", shareBalanceBefore);
        console2.log("Share balance after:", shareBalanceAfter);
        console2.log("Balance change:", shareBalanceAfter - shareBalanceBefore);
    }

    // === OPERATORS === //

    function vault_setOperator(uint256 operatorEntropy, bool approved)
        public
        updateGhostsWithType(OpType.ADMIN)
        asActor
    {
        _getVault().setOperator(_getRandomActor(operatorEntropy), approved);
    }

    function vault_requestRedeem_asOperator(uint256 shares, uint256 toEntropy, uint256 operatorEntropy)
        public
        updateGhostsWithType(OpType.REQUEST_REDEEM)
    {
        _requestRedeemAs(shares, toEntropy, _approvedOperator(operatorEntropy));
    }

    function vault_requestRedeem_asOperator_clamped(uint256 shares, uint256 toEntropy, uint256 operatorEntropy) public {
        shares = between(shares, 0, IShareToken(_getVault().share()).balanceOf(_getActor()));
        vault_requestRedeem_asOperator(shares, toEntropy, operatorEntropy);
    }

    function vault_redeem_asOperator(uint256 shares, uint256 toEntropy, uint256 operatorEntropy)
        public
        updateGhostsWithType(OpType.REMOVE)
    {
        _redeemAs(shares, toEntropy, _approvedOperator(operatorEntropy));
    }

    function vault_redeem_asOperator_clamped(uint256 shares, uint256 toEntropy, uint256 operatorEntropy) public {
        shares = between(shares, 0, _getVault().maxRedeem(_getActor()));
        vault_redeem_asOperator(shares, toEntropy, operatorEntropy);
    }

    /// @dev Property: an operator's deposit claim reverts while the controller fails the escrow-to-controller
    ///      restriction, even though the shares go to the operator. Every self-claim has receiver == controller,
    ///      where this check cannot differ from the share transfer's own.
    function vault_mint_asOperator(uint256 shares, uint256 operatorEntropy) public updateGhostsWithType(OpType.ADD) {
        IBaseVault vault = _getVault();
        require(Helpers.isAsyncVault(address(vault)));
        address controller = _getActor();
        address operator = _approvedOperator(operatorEntropy);

        address escrow = _getPoolEscrowForVault(vault);
        IShareToken share = IShareToken(vault.share());
        bool controllerCleared = share.checkTransferRestriction(escrow, controller, shares);
        uint256 operatorBefore = share.balanceOf(operator);
        uint256 escrowBefore = share.balanceOf(escrow);

        vm.prank(operator);
        IAsyncVault(address(vault)).mint(shares, operator, controller);

        t(controllerCleared || shares == 0, "operator claim bypassed the controller's transfer restriction");
        eq(share.balanceOf(operator) - operatorBefore, shares, "operator mint: receiver delta != shares");
        eq(escrowBefore - share.balanceOf(escrow), shares, "operator mint: escrow delta != shares");
    }

    /// @dev Bounded by the stored `maxMint`, not the `maxMint` view, which reads 0 for a restricted controller and
    ///      would hide exactly the case the property is about.
    function vault_mint_asOperator_clamped(uint256 shares, uint256 operatorEntropy) public {
        (uint128 maxMint,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
        vault_mint_asOperator(between(shares, 0, maxMint), operatorEntropy);
    }

    /// @dev A second actor the current actor has approved as its operator; prunes the call otherwise.
    function _approvedOperator(uint256 operatorEntropy) private view returns (address operator) {
        operator = _getRandomActor(operatorEntropy);
        require(operator != _getActor() && _getVault().isOperator(_getActor(), operator));
    }

    function vault_deposit(uint256 assets) public updateGhostsWithType(OpType.ADD) {
        // check if vault is sync or async
        bool isAsyncVault = Helpers.isAsyncVault(address(_getVault()));
        // Get vault
        IBaseVault vault = _getVault();
        _captureShareQueueState(vault.poolId(), vault.scId());

        uint256 shareUserB4 = IShareToken(vault.share()).balanceOf(_getActor());
        uint256 shareEscrowB4 = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));
        (uint128 pendingBefore,) = batchRequestManager.depositRequest(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, _getActor().toBytes32()
        );

        // NOTE: external calls above so need to prank directly here
        vm.prank(_getActor());
        uint256 shares = vault.deposit(assets, _getActor());

        // optimization values
        if (assets == 0) {
            maxSharesDepositNoAssets = int256(shares);
        }

        // Add ghost flip tracking for share queue state changes
        {
            bytes32 shareKey = keccak256(abi.encode(vault.poolId(), vault.scId()));

            // For sync vaults, shares are minted immediately. For async vaults, they're minted later.
            if (!isAsyncVault) {
                ghost_totalIssued[shareKey] += shares;
                ghost_totalShareSupply[shareKey] += shares;
                ghost_supplyMintEvents[shareKey] += shares;
            }

            // Check for share queue flip
            (uint128 deltaAfter, bool isPositiveAfter,,) = snapshotQueue.queuedShares(vault.poolId(), vault.scId());
            bytes32 key = _poolShareKey(vault.poolId(), vault.scId());
            uint128 deltaBefore = before_shareQueueDelta[key];
            bool isPositiveBefore = before_shareQueueIsPositive[key];

            if ((isPositiveBefore != isPositiveAfter) && (deltaBefore != 0 || deltaAfter != 0)) {
                ghost_flipCount[shareKey]++;
                console2.log("=== FLIP DETECTED IN VAULT_DEPOSIT ===");
            }
        }

        (uint128 pendingAfter,) = batchRequestManager.depositRequest(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, _getActor().toBytes32()
        );

        // Processed Deposit | E-2 | Global-1
        // for sync vaults, deposits are fulfilled and claimed immediately
        if (!isAsyncVault) {
            if (pendingBefore >= pendingAfter) {
                sumOfClaimedDeposits[vault.share()] += (pendingBefore - pendingAfter);
            }

            ghost_netSharePosition[keccak256(abi.encode(vault.poolId(), vault.scId()))] += int256(uint256(shares)); // encodes the share key; not state variable because of stack too deep

            sumOfSyncDepositsAsset[vault.asset()] += assets;
            sumOfSyncDepositsShare[vault.share()] += shares;
            userDepositProcessed[
                    vault.scId()
                ][spokeRegistry.vaultDetails(address(vault)).assetId][_getActor()] += assets;
            userRequestDeposited[
                    vault.scId()
                ][spokeRegistry.vaultDetails(address(vault)).assetId][_getActor()] += assets;

            _assertSharesProportionalToAssets(
                vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, assets, shares
            );
        }

        // Bal after
        uint256 shareUserAfter = IShareToken(vault.share()).balanceOf(_getActor());
        uint256 shareEscrowAfter = IShareToken(vault.share()).balanceOf(_getPoolEscrowForVault(vault));

        // NOTE: Intentionally unchecked - underflow indicates property violation (fuzzer debugging)
        // Might overflow
        unchecked {
            uint256 deltaUser = shareUserAfter - shareUserB4;
            uint256 deltaEscrow = shareEscrowB4 - shareEscrowAfter;
            emit DebugNumber(deltaUser);
            emit DebugNumber(assets);
            emit DebugNumber(deltaEscrow);

            if (RECON_EXACT_BAL_CHECK) {
                eq(deltaUser, assets, "Extra LP-2");
            }

            // NOTE: async vaults transfer shares from global escrow
            if (isAsyncVault) {
                eq(deltaUser, deltaEscrow, "7540-13");
            }

            // NOTE: sync vaults mint shares directly to the user
        }
    }

    function vault_deposit_clamped(uint256 assets) public {
        assets = between(assets, 0, _getVault().maxDeposit(_getActor()));

        vault_deposit(assets);
    }

    // Given a random value, see if the other one would yield more shares or lower cost
    // Not only check view
    // Also do it and test it via revert test
    // TODO: {Mint Deposit, Withdraw Redeem} Arb Test
    function vault_mint(uint256 shares) public updateGhostsWithType(OpType.ADD) {
        address to = _getActor();

        // Get vault
        IBaseVault vault = _getVault();
        _captureShareQueueState(vault.poolId(), vault.scId());

        // check if vault is sync or async
        bool isAsyncVault = Helpers.isAsyncVault(address(vault));

        (uint128 pendingBefore,) = batchRequestManager.depositRequest(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, to.toBytes32()
        );

        // NOTE: external calls above so need to prank directly here
        vm.prank(to);
        uint256 assets = vault.mint(shares, to);

        // optimization values
        if (assets == 0) {
            maxSharesMintNoAssets = int256(shares);
        }

        // Add ghost flip tracking for share queue state changes
        {
            bytes32 shareKey = keccak256(abi.encode(vault.poolId(), vault.scId()));

            // For sync vaults, shares are minted immediately. For async vaults, they're minted later.
            if (!isAsyncVault) {
                ghost_totalIssued[shareKey] += shares;
                ghost_totalShareSupply[shareKey] += shares;
                ghost_supplyMintEvents[shareKey] += shares;
            }

            // Check for share queue flip
            (uint128 deltaAfter, bool isPositiveAfter,,) = snapshotQueue.queuedShares(vault.poolId(), vault.scId());
            bytes32 key = _poolShareKey(vault.poolId(), vault.scId());
            uint128 deltaBefore = before_shareQueueDelta[key];
            bool isPositiveBefore = before_shareQueueIsPositive[key];

            if ((isPositiveBefore != isPositiveAfter) && (deltaBefore != 0 || deltaAfter != 0)) {
                ghost_flipCount[shareKey]++;
            }
        }

        (uint128 pendingAfter,) = batchRequestManager.depositRequest(
            vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, to.toBytes32()
        );

        // Processed Deposit | E-2
        // for sync vaults, deposits are fulfilled immediately
        // NOTE: async vaults don't request deposits but we need to track this value for the escrow balance property
        if (!isAsyncVault) {
            ghost_netSharePosition[keccak256(abi.encode(vault.poolId(), vault.scId()))] += int256(uint256(shares)); // encodes the share key; not state variable because of stack too deep
            userRequestDeposited[
                    vault.scId()
                ][spokeRegistry.vaultDetails(address(vault)).assetId][_getActor()] += assets;
            userDepositProcessed[
                    vault.scId()
                ][spokeRegistry.vaultDetails(address(vault)).assetId][_getActor()] += assets;
            sumOfSyncDepositsAsset[vault.asset()] += assets;

            sumOfSyncDepositsShare[vault.share()] += shares;
            if (pendingBefore >= pendingAfter) {
                sumOfClaimedDeposits[vault.share()] += (pendingBefore - pendingAfter);
            }
            _assertAssetsProportionalToShares(
                vault.poolId(), vault.scId(), spokeRegistry.vaultDetails(address(vault)).assetId, shares, assets
            );
        }
    }

    function vault_redeem(uint256 shares, uint256 toEntropy) public updateGhostsWithType(OpType.REMOVE) {
        _redeemAs(shares, toEntropy, _getActor());
    }

    function _redeemAs(uint256 shares, uint256 toEntropy, address caller) private {
        IBaseVault vault = _getVault();
        _captureShareQueueState(vault.poolId(), vault.scId());

        address to = _getRandomActor(toEntropy);
        address escrow = address(escrowFactory.escrow(vault.poolId()));

        // Bal b4. `redeem` pays `to`, not the controller, so the delta below has to be measured on `to` or a
        // payout to another actor reads as a zero-delta fee-on-transfer.
        uint256 tokenUserB4 = MockERC20(_getVault().asset()).balanceOf(to);
        uint256 tokenEscrowB4 = MockERC20(_getVault().asset()).balanceOf(escrow);

        // NOTE: external calls above so need to prank directly here
        vm.prank(caller);
        uint256 assets = _getVault().redeem(shares, to, _getActor());

        // NOTE: vault.redeem() does NOT call spoke.revoke() - it only transfers assets from escrow
        // Share revocation happens separately via AsyncRequestManager.revokedShares() when hub processes requests
        // Therefore, no ghost tracking needed here

        // Bal after
        uint256 tokenUserAfter = MockERC20(_getVault().asset()).balanceOf(to);
        uint256 tokenEscrowAfter = MockERC20(_getVault().asset()).balanceOf(escrow);

        // E-1
        sumOfClaimedRedemptions[_getVault().asset()] += assets;

        // NOTE: Intentionally unchecked - underflow indicates property violation (fuzzer debugging)
        // Might overflow
        unchecked {
            uint256 deltaUser = tokenUserAfter - tokenUserB4;

            // NOTE: Fee-on-transfer check - verifies actual transfer matches returned amount
            eq(deltaUser, assets, "fee-on-transfer-1");

            uint256 deltaEscrow = tokenEscrowB4 - tokenEscrowAfter;
            emit DebugNumber(deltaUser);
            emit DebugNumber(shares);
            emit DebugNumber(deltaEscrow);

            if (RECON_EXACT_BAL_CHECK) {
                eq(deltaUser, shares, "Extra LP-3");
            }

            eq(deltaUser, deltaEscrow, "7540-14");
        }
    }

    function vault_redeem_clamped(uint256 shares, uint256 toEntropy) public {
        shares = between(shares, 0, _getVault().maxRedeem(_getActor()));

        vault_redeem(shares, toEntropy);
    }

    function vault_withdraw(uint256 assets, uint256 toEntropy) public updateGhostsWithType(OpType.REMOVE) {
        IBaseVault vault = _getVault();
        _captureShareQueueState(vault.poolId(), vault.scId());

        address to = _getRandomActor(toEntropy);
        address escrow = address(escrowFactory.escrow(vault.poolId()));

        // Bal b4. `withdraw` pays `to`, not the controller, so measure `to` (see vault_redeem).
        uint256 tokenUserB4 = MockERC20(_getVault().asset()).balanceOf(to);
        uint256 tokenEscrowB4 = MockERC20(_getVault().asset()).balanceOf(escrow);

        // NOTE: external calls above so need to prank directly here
        vm.prank(_getActor());
        uint256 shares = _getVault().withdraw(assets, to, _getActor());

        // Bal after
        uint256 tokenUserAfter = MockERC20(_getVault().asset()).balanceOf(to);
        uint256 tokenEscrowAfter = MockERC20(_getVault().asset()).balanceOf(escrow);

        // E-1
        sumOfClaimedRedemptions[_getVault().asset()] += assets;

        // NOTE: Intentionally unchecked - underflow indicates property violation
        unchecked {
            uint256 deltaUser = tokenUserAfter - tokenUserB4;

            // NOTE: Fee-on-transfer check - verifies actual transfer matches returned amount
            eq(deltaUser, assets, "fee-on-transfer-withdraw-1");

            uint256 deltaEscrow = tokenEscrowB4 - tokenEscrowAfter;
            emit DebugNumber(deltaUser);
            emit DebugNumber(shares);
            emit DebugNumber(deltaEscrow);

            eq(deltaUser, deltaEscrow, "7540-withdraw-14");
        }
    }

    /// Helpers

    /// @dev Get the balance of the current assetErc20 and _getActor()
    function _getTokenAndBalanceForVault() internal view returns (uint256) {
        // Token
        uint256 amt = MockERC20(_getAsset()).balanceOf(_getActor());

        return amt;
    }
}
