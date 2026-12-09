// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ERC7540Properties} from "./ERC7540Properties.sol";

import {D18} from "../../../../src/misc/types/D18.sol";
import {CastLib} from "../../../../src/misc/libraries/CastLib.sol";
import {MathLib} from "../../../../src/misc/libraries/MathLib.sol";
import {IERC20, IERC20Metadata} from "../../../../src/misc/interfaces/IERC20.sol";

import {Escrow} from "../../../../src/core/spoke/Escrow.sol";
import {PoolId} from "../../../../src/core/types/PoolId.sol";
import {AssetId} from "../../../../src/core/types/AssetId.sol";
import {PricingLib} from "../../../../src/core/libraries/PricingLib.sol";
import {ShareClassId} from "../../../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../../../src/core/spoke/interfaces/IEscrow.sol";
import {VaultDetails} from "../../../../src/core/spoke/interfaces/ISpokeRegistry.sol";

import {IBaseVault} from "../../../../src/vaults/interfaces/IBaseVault.sol";
import {IAsyncVault} from "../../../../src/vaults/interfaces/IAsyncVault.sol";

import {console2} from "forge-std/console2.sol";

import {Setup} from "../Setup.sol";
import {vm} from "@chimera/Hevm.sol";
import {Asserts} from "@chimera/Asserts.sol";
import {Helpers} from "../utils/Helpers.sol";
import {IShareToken} from "../../../../src/token/interfaces/IShareToken.sol";

/// @notice Vault properties for Centrifuge vaults supporting both async and sync vault types
/// @dev Extends ERC-7540 standard properties with Centrifuge-specific validations
/// @dev See `ERC7540Properties` for reusable ERC-7540 standard properties
abstract contract VaultProperties is Setup, Asserts, ERC7540Properties {
    using CastLib for *;
    using MathLib for *;

    /// === Overridden Implementations === ///
    function vault_3(address asyncVaultTarget) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_3(clamped);
    }

    function vault_4(address asyncVaultTarget) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_4(clamped);
    }

    function vault_5(address asyncVaultTarget) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_5(clamped);
    }

    function vault_6_deposit(address asyncVaultTarget, uint256 amt) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_6_deposit(clamped, amt);
    }

    function vault_6_mint(address asyncVaultTarget, uint256 amt) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_6_mint(clamped, amt);
    }

    function vault_6_withdraw(address asyncVaultTarget, uint256 amt) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_6_withdraw(clamped, amt);
    }

    function vault_6_redeem(address asyncVaultTarget, uint256 amt) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_6_redeem(clamped, amt);
    }

    function vault_7(address asyncVaultTarget, uint256 shares) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_7(clamped, shares);
    }

    function vault_8(address asyncVaultTarget) public statelessTest {
        require(_canCheckProperties());
        address clamped = _clampVault(asyncVaultTarget);
        require(Helpers.isAsyncVault(clamped));
        ERC7540Properties.erc7540_8(clamped);
    }

    // NOTE: erc7540_9 ("if max[method] > 0, method(max) must not revert") is intentionally NOT wrapped. The
    // custom vault_maxDeposit/maxMint/maxWithdraw/maxRedeem properties below assert the same invariant but
    // tolerate the admin ops erc7540_9 does not: an unlinked vault, and a stranded claim from a direct
    // balanceSheet.issue.

    /// === Custom Properties === ///

    /// @dev Property: user can always maxDeposit if they have > 0 assets and are approved
    /// @dev Property: user can always deposit an amount between 1 and maxDeposit if they have > 0 assets and are approved
    /// @dev Property: maxDeposit should decrease by the amount deposited
    /// @dev Property: depositing maxDeposit blocks the user from depositing more
    /// @dev Property: depositing maxDeposit does not increase the pendingDeposit
    /// @dev Property: depositing maxDeposit doesn't mint more than maxMint shares
    /// @dev Property: For async vaults, validates Escrow share transfers
    /// @dev Property: For sync vaults, validates Escrow state changes
    function vault_maxDeposit(
        uint64,
        /* poolEntropy */
        uint32,
        /* scEntropy */
        uint256 depositAmount
    )
        public
        statelessTest
    {
        uint256 maxDepositBefore = _getVault().maxDeposit(_getActor());
        require(maxDepositBefore > 0, "must be able to deposit");

        depositAmount = between(depositAmount, 1, maxDepositBefore);

        PoolId poolId = _getVault().poolId();
        ShareClassId scId = _getVault().scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(_getVault())).assetId;

        (uint256 pendingDepositBefore,) =
            batchRequestManager.depositRequest(poolId, scId, assetId, _getActor().toBytes32());

        bool isAsyncVault = Helpers.isAsyncVault(address(_getVault()));

        PoolEscrowState memory escrowState = _analyzePoolEscrowState(poolId, scId);

        uint256 maxMintBefore;
        AsyncClaimState memory claimState;
        if (isAsyncVault) {
            claimState = _captureAsyncClaimStateBefore(_getVault(), _getActor());
            maxMintBefore = claimState.maxMintBefore;
        } else {
            maxMintBefore = syncManager.maxMint(_getVault(), _getActor());
        }

        vm.prank(_getActor());
        try _getVault().deposit(depositAmount, _getActor()) returns (uint256 shares) {
            console2.log(" === After Depositing: Max Deposit === ");
            uint256 maxDepositAfter = _getVault().maxDeposit(_getActor());

            if (isAsyncVault) {
                // For async vaults, validate Escrow share transfers
                claimState.sharesReturned = shares;
                _updateAsyncClaimStateAfter(claimState, _getVault(), _getActor());
                _validateAsyncVaultClaim(claimState, "vault_maxDeposit");

                // Tolerance: 1 share wei in assets + 1 (ceil rounding + floor distribution)
                uint256 depositTolerance = _asyncRoundTripTolerance(true);
                _validateAsyncMaxValueChange(
                    maxDepositBefore, maxDepositAfter, depositAmount, "Deposit", depositTolerance
                );
            } else {
                // For sync vaults, validate Escrow changes due to immediate deposit
                _updatePoolEscrowStateAfter(escrowState);
                _validateSyncMaxValueChange(maxDepositBefore, maxDepositAfter, depositAmount, "Deposit", escrowState);

                _logPoolEscrowAnalysis("Deposit", maxDepositBefore, maxDepositAfter, depositAmount, escrowState);
            }

            if (depositAmount == maxDepositBefore) {
                (uint256 pendingDeposit,) =
                    batchRequestManager.depositRequest(poolId, scId, assetId, _getActor().toBytes32());

                eq(pendingDeposit, pendingDepositBefore, "pendingDeposit should not increase");

                // Verify shares minted don't exceed maxMint for both vault types
                lte(shares, maxMintBefore, "shares minted surpass maxMint");

                // Verify maxMint is exhausted after maxDeposit
                uint256 maxMintAfter;
                if (isAsyncVault) {
                    (maxMintAfter,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
                    // NOTE: For async vaults, deposit(maxDeposit) can leave rounding dust in maxMint
                    // due to the shares -> assets -> shares round-trip losing precision.
                    // It is recommended to use mint() to claim deposit request instead
                    lte(maxMintAfter, maxMintBefore, "maxMint should not increase after maxDeposit");
                } else {
                    maxMintAfter = syncManager.maxMint(_getVault(), _getActor());
                    eq(maxMintAfter, 0, "maxMint should be 0 after maxDeposit");
                }
            }
        } catch (bytes memory err) {
            bool expectedError = checkError(err, "VaultNotLinked()");
            // For async vaults, validate failure reason
            if (isAsyncVault && !expectedError) {
                _validateAsyncDepositFailure(depositAmount);
            } else {
                console2.log("Sync vault deposit failed - likely due to transfer restrictions");
            }
        }
    }

    /// @dev Property: user can always maxMint if they have > 0 assets and are approved
    /// @dev Property: user can always mint an amount between 1 and maxMint if they have > 0 assets and are approved
    /// @dev Property: maxMint should be 0 after using maxMint as mintAmount
    /// @dev Property: minting maxMint should not mint more than maxDeposit shares
    function vault_maxMint(
        uint64,
        /* poolEntropy */
        uint32,
        /* scEntropy */
        uint256 mintAmount
    )
        public
        statelessTest
    {
        uint256 maxMintBefore = _getVault().maxMint(_getActor());
        uint256 maxDepositBefore = _getVault().maxDeposit(_getActor());
        bool isAsyncVault = Helpers.isAsyncVault(address(_getVault()));
        require(maxMintBefore > 0, "must be able to mint");

        mintAmount = between(mintAmount, 1, maxMintBefore);

        PoolId poolId = _getVault().poolId();
        ShareClassId scId = _getVault().scId();

        // === Escrow State Analysis Before Mint ===
        PoolEscrowState memory escrowState = _analyzePoolEscrowState(poolId, scId);

        AsyncClaimState memory claimState;
        if (isAsyncVault) {
            claimState = _captureAsyncClaimStateBefore(_getVault(), _getActor());
        }

        vm.prank(_getActor());
        try _getVault().mint(mintAmount, _getActor()) returns (uint256 assets) {
            uint256 maxMintAfter = _getVault().maxMint(_getActor());
            uint256 maxDepositAfter = _getVault().maxDeposit(_getActor());

            if (isAsyncVault) {
                claimState.sharesReturned = mintAmount;
                _updateAsyncClaimStateAfter(claimState, _getVault(), _getActor());
                _validateAsyncVaultClaim(claimState, "vault_maxMint");

                // Tolerance: 1 wei conversion + 1 floor distribution (per dimension)
                _validateAsyncMaxValueChange(
                    maxMintBefore, maxMintAfter, mintAmount, "Mint", _asyncRoundTripTolerance(false)
                );
                _validateAsyncMaxValueChange(
                    maxDepositBefore, maxDepositAfter, assets, "Deposit", _asyncRoundTripTolerance(true)
                );
            } else {
                // For sync vaults, validate Escrow changes due to immediate mint
                _updatePoolEscrowStateAfter(escrowState);
                _validateSyncMaxValueChange(maxMintBefore, maxMintAfter, assets, "Mint", escrowState);
                _validateSyncMaxValueChange(maxDepositBefore, maxDepositAfter, assets, "Deposit", escrowState);

                _logPoolEscrowAnalysis("Mint", maxMintBefore, maxMintAfter, mintAmount, escrowState);
            }

            if (mintAmount == maxMintBefore) {
                uint256 maxMintVaultAfter = _getVault().maxMint(_getActor());

                eq(maxMintVaultAfter, 0, "maxMint in vault should be 0 after maxMint");

                // `maxDeposit` converts `state.maxMint` Down while `mint` converts the same shares at the same
                // `depositPrice` Up, so an async claim whose conversion is inexact charges exactly one unit more
                // than `maxDeposit` advertised — `ceil - floor <= 1` bounds it there. The sync path stays strict:
                // its round trip is a floor then a ceil of one ratio, so it cannot exceed the budget at all.
                lte(
                    assets, isAsyncVault ? maxDepositBefore + 1 : maxDepositBefore, "assets consumed surpass maxDeposit"
                );

                uint256 maxMintManagerAfter;
                if (Helpers.isAsyncVault(address(_getVault()))) {
                    (maxMintManagerAfter,,,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
                } else {
                    maxMintManagerAfter = syncManager.maxMint(_getVault(), _getActor());
                }
                eq(maxMintManagerAfter, 0, "maxMintManagerAfter in request should be 0 after maxMint");
            }
        } catch (bytes memory err) {
            // Determine vault type for proper validation
            bool isAsyncVaultCheck = Helpers.isAsyncVault(address(_getVault()));
            bool expectedError = checkError(err, "VaultNotLinked()");

            if (isAsyncVaultCheck && !expectedError) {
                _validateAsyncMintFailure(mintAmount);
            } else {
                console2.log("Sync vault mint failed - likely due to transfer restrictions");
            }
        }
    }

    /// @dev Property: user can always maxWithdraw if they have > 0 shares and are approved
    /// @dev Property: user can always withdraw an amount between 1 and maxWithdraw if they have > 0 shares and are
    /// approved
    /// @dev Property: maxWithdraw should decrease by the amount withdrawn
    function vault_maxWithdraw(
        uint64,
        /* poolEntropy */
        uint32,
        /* scEntropy */
        uint256 withdrawAmount
    )
        public
        statelessTest
    {
        uint256 maxWithdrawBefore = _getVault().maxWithdraw(_getActor());
        require(maxWithdrawBefore > 0, "must be able to withdraw");

        withdrawAmount = between(withdrawAmount, 1, maxWithdrawBefore);

        vm.prank(_getActor());
        try _getVault().withdraw(withdrawAmount, _getActor(), _getActor()) returns (uint256 shares) {
            uint256 maxWithdrawAfter = _getVault().maxWithdraw(_getActor());
            uint256 difference = maxWithdrawBefore - withdrawAmount;
            uint256 assets = _getVault().convertToAssets(shares);

            t(difference == maxWithdrawAfter, "rounding error in maxWithdraw");

            if (withdrawAmount == maxWithdrawBefore) {
                eq(maxWithdrawAfter, 0, "maxWithdrawAfter should be 0 if withdrawAmount == maxWithdrawBefore");
                lte(assets, maxWithdrawBefore, "assets withdrawn surpass maxWithdraw");
            }
        } catch (bytes memory err) {
            // Determine vault type for proper validation
            bool isAsyncVault = Helpers.isAsyncVault(address(_getVault()));
            bool expectedError = checkError(err, "VaultNotLinked()");

            if (isAsyncVault && !expectedError) {
                bool unknownFailure = _validateAsyncWithdrawFailure(withdrawAmount);
                t(!unknownFailure, "Async vault withdraw failed for unknown reason");
            } else {
                console2.log("Sync vault withdraw failed - likely due to transfer restrictions");
            }
        }
    }

    /// @dev Property: user can always maxRedeem if they have > 0 shares and are approved
    /// @dev Property: user can always redeem an amount between 1 and maxRedeem if they have > 0 shares and are approved
    /// @dev Property: redeeming maxRedeem does not increase the pendingRedeem
    function vault_maxRedeem(
        uint64,
        /* poolEntropy */
        uint32,
        /* scEntropy */
        uint256 redeemAmount
    )
        public
        statelessTest
    {
        uint256 maxRedeemBefore = _getVault().maxRedeem(_getActor());
        uint256 maxWithdrawBefore = _getVault().maxWithdraw(_getActor());
        require(maxRedeemBefore > 0, "must be able to redeem");

        redeemAmount = between(redeemAmount, 1, maxRedeemBefore);

        PoolId poolId = _getVault().poolId();
        ShareClassId scId = _getVault().scId();
        AssetId assetId = spokeRegistry.vaultDetails(address(_getVault())).assetId;

        (, uint32 latestRedeemApproval,,) = batchRequestManager.epochId(poolId, scId, assetId);

        // Fetch the actual approved share amount for this epoch
        (uint128 approvedShareAmount,,,,,) =
            batchRequestManager.epochRedeemAmounts(poolId, scId, assetId, latestRedeemApproval);

        (uint256 pendingRedeemBefore,) =
            batchRequestManager.redeemRequest(poolId, scId, assetId, _getActor().toBytes32());

        vm.prank(_getActor());
        try _getVault().redeem(redeemAmount, _getActor(), _getActor()) returns (uint256 assets) {
            uint256 maxRedeemAfter = _getVault().maxRedeem(_getActor());
            uint256 difference = maxRedeemBefore - redeemAmount;

            // maxRedeemAfter needs to at least be decreased by the difference amount
            gte(difference, maxRedeemAfter, "maxRedeemAfter isn't sufficiently decreased");

            if (redeemAmount == maxRedeemBefore) {
                (uint256 pendingRedeem,) =
                    batchRequestManager.redeemRequest(poolId, scId, assetId, _getActor().toBytes32());

                eq(maxRedeemAfter, 0, "maxRedeemAfter should be 0 if redeemAmount == maxRedeemBefore");
                eq(pendingRedeem, pendingRedeemBefore, "pendingRedeem should not increase");

                // The cross-unit bound, mirroring `vault_maxMint` and `vault_maxWithdraw`. Exact here with no
                // tolerance: `maxRedeem` floors `state.maxWithdraw` into shares and `redeem` floors the same ratio
                // back into assets, so `floor(floor(W/c) * c) <= W`. Unlike the deposit side there is no Down/Up
                // split, because `redeem` returns the floored leg and only charges the ceiled one against the state.
                lte(assets, maxWithdrawBefore, "assets received surpass maxWithdraw");
            }
        } catch {
            // precondition: redeeming more than 1 wei
            // NOTE: this is because maxRedeem rounds up so there's always 1 wei that can't be redeemed
            if (redeemAmount > 1) {
                t(approvedShareAmount < redeemAmount, "reverts on redeem for approved amount");
            }
        }
    }

    /// @dev Property: SyncManager.maxMint never overflows uint128
    /// @dev Ensures safe conversion from assets to shares for sync vaults
    function vault_sync_maxMint_no_overflow() public statelessTest {
        if (Helpers.isAsyncVault(address(_getVault()))) {
            return;
        }

        uint256 maxMint = syncManager.maxMint(_getVault(), _getActor());
        lte(maxMint, type(uint128).max, "SyncManager.maxMint must not exceed uint128.max");
    }

    /// @dev Property: SyncManager.maxDeposit never results in shares exceeding uint128
    /// @dev Ensures that converting maxDeposit to shares stays within uint128 bounds
    function vault_sync_maxDeposit_no_overflow() public statelessTest {
        if (Helpers.isAsyncVault(address(_getVault()))) {
            return;
        }

        uint256 maxDeposit = syncManager.maxDeposit(_getVault(), _getActor());
        if (maxDeposit > 0) {
            uint256 shares = syncManager.convertToShares(_getVault(), maxDeposit);
            lte(shares, type(uint128).max, "Shares from maxDeposit must not exceed uint128.max");
        }
    }

    /// === Helper Functions === ///

    /// @dev Captures Escrow state for validation analysis
    struct PoolEscrowState {
        IEscrow poolEscrow;
        address asset;
        ShareClassId scId;
        uint256 tokenId;
        uint128 totalBefore;
        uint128 totalAfter;
        uint128 reservedBefore;
        uint128 reservedAfter;
        uint128 availableBalanceBefore;
        uint128 availableBalanceAfter;
        // total > reserved before
        bool isNormalStateBefore;
        // total > reserved after
        bool isNormalStateAfter;
    }

    /// @notice Tracks share balances for async vault claim operations
    /// @dev During claim operations (vault.deposit/mint), shares transfer from Escrow to receiver
    struct AsyncClaimState {
        uint256 poolEscrowSharesBefore;
        uint256 poolEscrowSharesAfter;
        uint256 receiverSharesBefore;
        uint256 receiverSharesAfter;
        uint256 sharesReturned;
        uint128 maxMintBefore;
        uint128 maxMintAfter;
    }

    /// @dev Analyzes Escrow state before operations
    /// @param poolId The pool identifier
    /// @param scId The share class identifier
    /// @return state Escrow state analysis results
    function _analyzePoolEscrowState(PoolId poolId, ShareClassId scId)
        internal
        view
        returns (PoolEscrowState memory state)
    {
        state.poolEscrow = escrowFactory.escrow(poolId);
        state.asset = address(_getVault().asset());
        state.scId = scId;
        state.tokenId = 0; // ERC20 tokens use tokenId 0

        // Capture raw holding values before operation
        (state.totalBefore, state.reservedBefore) =
            Escrow(payable(address(state.poolEscrow))).holding(scId, state.asset, state.tokenId);

        // Calculate derived values before operation
        state.availableBalanceBefore = state.poolEscrow.availableBalanceOf(scId, state.asset, state.tokenId);
        state.isNormalStateBefore = state.totalBefore > state.reservedBefore;

        // Initialize after values (will be updated later)
        state.totalAfter = state.totalBefore;
        state.reservedAfter = state.reservedBefore;
        state.availableBalanceAfter = state.availableBalanceBefore;
        state.isNormalStateAfter = state.isNormalStateBefore;
    }

    /// @dev Updates Escrow state after operation for post-validation
    /// @param state The state struct to update
    function _updatePoolEscrowStateAfter(PoolEscrowState memory state) internal view {
        // Capture raw holding values after operation
        (state.totalAfter, state.reservedAfter) =
            Escrow(payable(address(state.poolEscrow))).holding(state.scId, state.asset, state.tokenId);

        // Calculate derived values after operation
        state.availableBalanceAfter = state.poolEscrow.availableBalanceOf(state.scId, state.asset, state.tokenId);
        state.isNormalStateAfter = state.totalAfter > state.reservedAfter;
    }

    /// @dev Computes tolerance for async vault round-trip conversion rounding
    /// @param isAssetTolerance true = tolerance in asset terms (for Deposit), false = in share terms (for Mint)
    /// @return tolerance The maximum rounding error from ceil(x/price)→floor(result*price) round-trip
    function _asyncRoundTripTolerance(bool isAssetTolerance) internal view returns (uint256) {
        if (isAssetTolerance) {
            // `maxDeposit` is derived from `maxMint` at the actor's FULFILLMENT price, so the tolerance has to be
            // quoted in that same price domain. `convertToAssets` quotes at the current registry price, which
            // under-shoots as soon as the share price moves between fulfillment and claim.
            D18 depositPrice = _actorDepositPrice();

            // Degenerate price check: if 1 full share converts to 0 assets the price is near-zero and the
            // comparison is meaningless.
            if (depositPrice.isZero()) return type(uint256).max;
            uint256 oneFullShareInAssets =
                _shareToAssetsAt(10 ** IERC20Metadata(_getVault().share()).decimals(), depositPrice);
            if (oneFullShareInAssets == 0) return type(uint256).max;

            // Normal case: ceiling division debits at most 1 share wei, and the floor on the way back to assets
            // loses at most 1 asset wei.
            return _shareToAssetsAt(1, depositPrice) + 1;
        } else {
            uint256 oneFullAssetInShares =
                _getVault().convertToShares(10 ** IERC20Metadata(_getVault().asset()).decimals());
            if (oneFullAssetInShares == 0) return type(uint256).max;

            return _getVault().convertToShares(1) + 1;
        }
    }

    /// @dev The actor's weighted-average deposit price, i.e. the price `maxDeposit` is derived at.
    function _actorDepositPrice() internal view returns (D18 depositPrice) {
        (,, depositPrice,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());
    }

    /// @dev Shares -> assets at an explicit `priceAssetPerShare`, rounded up, mirroring the manager's conversion.
    function _shareToAssetsAt(uint256 shares, D18 priceAssetPerShare) internal view returns (uint256) {
        VaultDetails memory vaultDetails = spokeRegistry.vaultDetails(address(_getVault()));

        return PricingLib.shareToAssetAmount(
            _getVault().share(),
            shares.toUint128(),
            vaultDetails.asset,
            vaultDetails.tokenId,
            priceAssetPerShare,
            MathLib.Rounding.Up
        );
    }

    /// @dev Validates AsyncVault max value changes
    /// @param operationAmount The operation amount (shares for maxMint, assets for maxDeposit)
    /// @param operationName The name of the operation ("Deposit" or "Mint")
    /// @param tolerance The vault-aware rounding tolerance (from _asyncRoundTripTolerance)
    function _validateAsyncMaxValueChange(
        uint256 maxValueBefore,
        uint256 maxValueAfter,
        uint256 operationAmount,
        string memory operationName,
        uint256 tolerance
    ) internal {
        // Skip validation when price is degenerate (tolerance sentinel from _asyncRoundTripTolerance)
        if (tolerance == type(uint256).max) return;

        uint256 expectedMaxValueAfter = maxValueBefore > operationAmount ? maxValueBefore - operationAmount : 0;

        lte(
            maxValueAfter,
            expectedMaxValueAfter + tolerance,
            string.concat("Async ", operationName, ": maxValue should decrease by approximately operationAmount")
        );
        gte(
            maxValueAfter,
            expectedMaxValueAfter > tolerance ? expectedMaxValueAfter - tolerance : 0,
            string.concat("Async ", operationName, ": maxValue should not decrease by more than operationAmount")
        );
    }

    /// @dev Validates SyncVault max value changes with Escrow state validation
    /// @param operationName The name of the operation ("Deposit" or "Mint")
    function _validateSyncMaxValueChange(
        uint256 maxValueBefore,
        uint256 maxValueAfter,
        uint256 assetAmount,
        string memory operationName,
        PoolEscrowState memory state
    ) internal {
        t(
            state.reservedAfter == state.reservedBefore,
            string.concat(operationName, ": reserved amount should not change")
        );

        t(
            state.totalBefore + uint128(assetAmount) == state.totalAfter,
            string.concat(operationName, ": total should increase by asset amount")
        );

        // === SyncVault Scenario-Based Validation ===
        if (state.isNormalStateBefore && state.isNormalStateAfter) {
            // Scenario 1: Normal -> Normal (total > reserved before and after)
            // SyncVault: maxDeposit = maxReserve - availableBalance

            // For Mint operations, convert assetAmount to shares; for Deposit, use as-is
            uint256 expectedDecrease = (keccak256(bytes(operationName)) == keccak256(bytes("Mint")))
                ? _getVault().convertToShares(assetAmount)
                : assetAmount;

            // Floor division rounding tolerance depends on the operation:
            // - Deposit path: maxDeposit is in assets, ±1 covers floor(maxShares/decimalFactor)
            // - Mint path: maxMint is in shares, but expectedDecrease uses convertToShares(assets)
            //   which is a lossy roundtrip. At extreme prices, mint(1 share) → ceil → 1 asset,
            //   but convertToShares(1 asset) → 1e12 shares. The minimum detectable change in
            //   maxMint is convertToShares(1 asset), so tolerance must be proportional.
            uint256 tolerance;
            if (keccak256(bytes(operationName)) == keccak256(bytes("Mint"))) {
                tolerance = _getVault().convertToShares(1);
                if (tolerance == 0) tolerance = 1;
            } else {
                tolerance = 1;
            }

            uint256 expectedAfter = maxValueBefore - expectedDecrease;
            uint256 lowerBound = expectedAfter > tolerance ? expectedAfter - tolerance : 0;
            bool withinBounds = maxValueAfter >= lowerBound && maxValueAfter <= expectedAfter + tolerance;

            // Handle conversion cap: when maxDeposit/maxMint is constrained by _maxConvertibleAssets
            // (not maxReserve - availableBalance), the actual decrease can be 0 or less than expected
            // because the conversion cap stays constant regardless of available balance changes.
            // This occurs with extreme decimal mismatches (e.g., 6-decimal asset → 18-decimal shares).
            bool isConversionCapped = maxValueAfter == maxValueBefore;

            t(
                withinBounds || isConversionCapped,
                string.concat("Sync Normal->Normal: max", operationName, " should decrease by ~exact amount")
            );
        } else if (!state.isNormalStateBefore && !state.isNormalStateAfter) {
            // Scenario 2: Critical -> Critical (total ≤ reserved before and after)
            // SyncVault: In critical state, maxDeposit = maxReserve - availableBalance
            // When maxReserve = uint128.max, maxDeposit can be very large even in critical state

            // Key insight: SyncVault doesn't return 0 in critical state like AsyncVault does
            // Instead, it follows: maxDeposit = maxReserve - availableBalance
            // The "critical" state only means total ≤ reserved, not that maxDeposit = 0

            t(
                maxValueAfter == maxValueBefore,
                string.concat(
                    "Sync Critical->Critical: max",
                    operationName,
                    " should not decrease due to availableBalance being zero"
                )
            );
        } else if (!state.isNormalStateBefore && state.isNormalStateAfter) {
            // Scenario 3: Critical -> Normal (total ≤ reserved before, total > reserved after)
            // SyncVault: Both before and after follow maxReserve - availableBalance calculation
            // The availableBalance calculation changes during Escrow state transitions

            // SyncVault Critical->Normal: Calculate expected decrease based on actual availableBalance change
            // This is more accurate than using assetAmount directly
            uint256 actualDecrease = maxValueBefore - maxValueAfter;

            // Calculate expected decrease based on actual availableBalance change
            uint256 availableBalanceChange = state.availableBalanceAfter - state.availableBalanceBefore;

            // For Mint operations, we need to convert availableBalance change to shares to compare in the same units
            // For Deposit operations, both values are already in asset units
            uint256 expectedAmount;
            uint256 lowerBound;
            uint256 upperBound;

            if (keccak256(bytes(operationName)) == keccak256(bytes("Mint"))) {
                // Convert availableBalance change to shares for Mint operations
                expectedAmount = _getVault().convertToShares(availableBalanceChange);
            } else {
                // For Deposit operations, use availableBalance change directly
                expectedAmount = availableBalanceChange;
            }

            // Add tolerance for rounding errors (±2)
            lowerBound = expectedAmount > 2 ? expectedAmount - 2 : 0;
            upperBound = expectedAmount + 2;

            console2.log("actualDecrease: ", actualDecrease);
            console2.log("lowerBound: ", lowerBound);
            console2.log("upperBound: ", upperBound);

            // Allow actualDecrease to be 0 when conversion cap is limiting maxDeposit
            // This happens when decimal mismatch causes overflow protection to activate
            bool withinBounds = actualDecrease >= lowerBound && actualDecrease <= upperBound;
            bool isConversionCapped = actualDecrease == 0 && maxValueBefore == maxValueAfter;

            if (isConversionCapped) {
                console2.log(
                    "WARNING: maxDeposit unchanged - likely constrained by conversion cap due to decimal mismatch"
                );
            }

            t(
                withinBounds || isConversionCapped,
                string.concat(
                    "Sync Critical->Normal: max",
                    operationName,
                    " decrease should be within bounds or unchanged due to conversion cap"
                )
            );

            // The before value should follow maxReserve logic (could be large)
            // Use expectedAmount which is already converted to the correct units based on operation type
            t(
                maxValueBefore >= expectedAmount,
                string.concat("Sync Critical->Normal: max", operationName, "Before should be >= expected amount")
            );
        } else {
            // Scenario 4: Normal -> Critical (total > reserved before, total ≤ reserved after)
            // This should be theoretically impossible since we're only adding funds via deposits
            t(false, string.concat("Sync Invalid transition: Normal->Critical impossible for ", operationName));
        }
    }

    /// @dev Logs Escrow analysis for debugging
    /// @param operationName The name of the operation ("Deposit" or "Mint")
    /// @param maxValueBefore The maximum operation value before
    /// @param maxValueAfter The maximum operation value after
    /// @param operationAmount The operation amount
    /// @param state The Escrow state
    function _logPoolEscrowAnalysis(
        string memory operationName,
        uint256 maxValueBefore,
        uint256 maxValueAfter,
        uint256 operationAmount,
        PoolEscrowState memory state
    ) internal pure {
        console2.log(string.concat("=== Escrow Analysis (", operationName, ") ==="));
        console2.log(
            "Available balance before/after: %d / %d", state.availableBalanceBefore, state.availableBalanceAfter
        );
        console2.log(string.concat("Max", operationName, " before/after: %d / %d"), maxValueBefore, maxValueAfter);
        console2.log(string.concat(operationName, "Amount: %d"), operationAmount);
    }

    /// @dev Captures async claim state before vault.deposit() operation
    /// @notice Tracks Escrow and receiver share balances
    function _captureAsyncClaimStateBefore(IBaseVault vault, address receiver)
        internal
        view
        returns (AsyncClaimState memory state)
    {
        address shareToken = vault.share();
        address poolEscrowAddr = _getPoolEscrowForVault(vault);

        state.poolEscrowSharesBefore = IERC20(shareToken).balanceOf(poolEscrowAddr);
        state.receiverSharesBefore = IERC20(shareToken).balanceOf(receiver);

        (state.maxMintBefore,,,,,,,,,) = asyncRequestManager.investments(vault, _getActor());
        return state;
    }

    /// @dev Updates async claim state after vault.deposit() operation
    /// @notice Updates the state struct with post-operation values
    function _updateAsyncClaimStateAfter(AsyncClaimState memory state, IBaseVault vault, address receiver)
        internal
        view
    {
        address shareToken = vault.share();
        address poolEscrowAddr = _getPoolEscrowForVault(vault);

        state.poolEscrowSharesAfter = IERC20(shareToken).balanceOf(poolEscrowAddr);
        state.receiverSharesAfter = IERC20(shareToken).balanceOf(receiver);

        (state.maxMintAfter,,,,,,,,,) = asyncRequestManager.investments(vault, _getActor());
    }

    /// @dev Validates async vault claim operations
    /// @notice During claims, Escrow shares transfer to receiver
    /// @notice This validation works for all cases including when sharesReturned == 0
    function _validateAsyncVaultClaim(AsyncClaimState memory state, string memory operationName) internal {
        uint256 poolEscrowDecrease = state.poolEscrowSharesBefore - state.poolEscrowSharesAfter;
        uint256 receiverIncrease = state.receiverSharesAfter - state.receiverSharesBefore;
        eq(
            poolEscrowDecrease,
            state.sharesReturned,
            string.concat(operationName, ": Escrow must decrease by exact shares returned")
        );
        eq(
            receiverIncrease,
            state.sharesReturned,
            string.concat(operationName, ": receiver must receive exact shares returned")
        );
        eq(
            poolEscrowDecrease,
            receiverIncrease,
            string.concat(operationName, ": shares leaving Escrow must equal shares received")
        );

        uint128 maxMintDecrease = state.maxMintBefore - state.maxMintAfter;
        gte(
            maxMintDecrease,
            state.sharesReturned,
            string.concat(operationName, ": maxMint must decrease by at least shares returned")
        );
        lte(
            maxMintDecrease,
            state.sharesReturned + 1,
            string.concat(operationName, ": maxMint must decrease by at at most shares returned +1 due to rounding")
        );
    }

    /// @dev Since we deploy and set addresses via handlers
    // We can have zero values initially
    // We have these checks to prevent false positives
    // This is tightly coupled to our system
    // A simpler system with no actors would not need these checks
    // Although they don't hurt
    // NOTE: We could also change the entire properties to handlers and we would be ok as well
    function _canCheckProperties() internal view returns (bool) {
        if (RECON_SKIP_ERC7540) {
            return false;
        }
        if (address(_getVault()) == address(0)) {
            return false;
        }
        if (_getShareToken() == address(0)) {
            return false;
        }
        if (address(fullRestrictions) == address(0)) {
            return false;
        }
        if (_getAsset() == address(0)) {
            return false;
        }

        return true;
    }

    /// @dev Helper to validate async vault deposit failures
    function _validateAsyncDepositFailure(uint256 depositAmount) internal {
        (uint128 maxMintState,, D18 depositPrice,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());

        if (!depositPrice.isZero()) {
            VaultDetails memory vaultDetails = spokeRegistry.vaultDetails(address(_getVault()));
            uint128 sharesUp = PricingLib.assetToShareAmount(
                _getVault().share(),
                vaultDetails.asset,
                vaultDetails.tokenId,
                depositAmount.toUint128(),
                depositPrice,
                MathLib.Rounding.Up
            );

            if (sharesUp > maxMintState) {
                console2.log("Deposit failed - calculated shares exceed maxMint due to rounding");
                return;
            }
        }

        // Check pending cancellation
        (,,,,,,,, bool pendingCancel,) = asyncRequestManager.investments(_getVault(), _getActor());
        if (pendingCancel) {
            console2.log("Deposit failed - pending cancellation");
            return;
        }

        t(false, "Async vault deposit failed for unknown reason");
    }

    /// @dev Helper to validate async vault mint failures
    function _validateAsyncMintFailure(uint256 mintAmount) internal {
        (,, D18 depositPrice,,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());

        if (!depositPrice.isZero()) {
            VaultDetails memory vaultDetails = spokeRegistry.vaultDetails(address(_getVault()));
            uint256 assetsRequired = PricingLib.shareToAssetAmount(
                _getVault().share(),
                mintAmount.toUint128(),
                vaultDetails.asset,
                vaultDetails.tokenId,
                depositPrice,
                MathLib.Rounding.Up
            );

            uint256 maxDepositCurrent = _getVault().maxDeposit(_getActor());
            if (assetsRequired > maxDepositCurrent) {
                console2.log("Mint failed - calculated assets exceed maxDeposit due to rounding");
                return;
            }
        }

        // Check pending cancellation
        (,,,,,,,, bool pendingCancel,) = asyncRequestManager.investments(_getVault(), _getActor());
        if (pendingCancel) {
            console2.log("Mint failed - pending cancellation");
            return;
        }

        t(false, "Async vault mint failed for unknown reason");
    }

    /// @dev Helper to validate async vault withdraw failures
    function _validateAsyncWithdrawFailure(uint256 withdrawAmount) internal view returns (bool) {
        (,,, D18 redeemPrice,,,,,,) = asyncRequestManager.investments(_getVault(), _getActor());

        if (!redeemPrice.isZero()) {
            // Calculate shares required for the withdraw using exact AsyncRequestManager logic
            VaultDetails memory vaultDetails = spokeRegistry.vaultDetails(address(_getVault()));
            uint128 sharesRequired = PricingLib.assetToShareAmount(
                _getVault().share(),
                vaultDetails.asset,
                vaultDetails.tokenId,
                withdrawAmount.toUint128(),
                redeemPrice,
                MathLib.Rounding.Up
            );

            // Check if shares would exceed maxRedeem
            uint256 maxRedeemCurrent = _getVault().maxRedeem(_getActor());
            if (sharesRequired > maxRedeemCurrent) {
                console2.log("Withdraw failed - calculated shares exceed maxRedeem due to rounding");
                return false;
            }
        }

        // Check pending cancellation
        (,,,,,,,, bool pendingCancel,) = asyncRequestManager.investments(_getVault(), _getActor());
        if (pendingCancel) {
            console2.log("Withdraw failed - pending cancellation");
            return false;
        }

        return true;
    }

    /// @dev Property: the ERC-7540 request views report the manager's stored request state, and each claimable-cancel
    ///      view reports the stored amount exactly when the controller clears the transfer its claim would make, 0
    ///      otherwise. The deposit side is async-only; every vault redeems asynchronously.
    function vault_requestViews_match_manager() public statelessTest {
        IBaseVault vault = _getVault();
        require(address(vault) != address(0));
        address user = _getActor();
        IAsyncVault views = IAsyncVault(address(vault));
        IShareToken share = IShareToken(vault.share());
        (
            ,,,,
            uint128 pendingDeposit,
            uint128 pendingRedeem,
            uint128 cancelDeposit,
            uint128 cancelRedeem,
            bool pendingCancelDeposit,
            bool pendingCancelRedeem
        ) = asyncRequestManager.investments(vault, user);

        eq(views.pendingRedeemRequest(REQUEST_ID, user), pendingRedeem, "pendingRedeemRequest != stored");
        eq(views.claimableRedeemRequest(REQUEST_ID, user), vault.maxRedeem(user), "claimableRedeemRequest != maxRedeem");
        t(views.pendingCancelRedeemRequest(REQUEST_ID, user) == pendingCancelRedeem, "pendingCancelRedeem != stored");
        bool redeemCleared = share.checkTransferRestriction(_getPoolEscrowForVault(vault), user, cancelRedeem);
        eq(
            views.claimableCancelRedeemRequest(REQUEST_ID, user),
            redeemCleared ? cancelRedeem : 0,
            "claimableCancelRedeemRequest != stored amount gated by the restriction"
        );

        if (!Helpers.isAsyncVault(address(vault))) return;

        eq(views.pendingDepositRequest(REQUEST_ID, user), pendingDeposit, "pendingDepositRequest != stored");
        eq(
            views.claimableDepositRequest(REQUEST_ID, user),
            vault.maxDeposit(user),
            "claimableDepositRequest != maxDeposit"
        );
        t(views.pendingCancelDepositRequest(REQUEST_ID, user) == pendingCancelDeposit, "pendingCancelDeposit != stored");
        bool depositCleared = share.checkTransferRestriction(user, address(0), vault.convertToShares(cancelDeposit));
        eq(
            views.claimableCancelDepositRequest(REQUEST_ID, user),
            depositCleared ? cancelDeposit : 0,
            "claimableCancelDepositRequest != stored amount gated by the restriction"
        );
    }
}
