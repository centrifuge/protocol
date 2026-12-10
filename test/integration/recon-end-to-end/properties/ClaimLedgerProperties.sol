// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ActorClaimProperties} from "./ActorClaimProperties.sol";

import {RequestId} from "../../../../src/core/types/RequestId.sol";

import {BucketReference} from "../../../vaults/BucketReference.sol";

import {IRequestPolicy} from "../../../../src/vaults/policies/interfaces/IVaultPlugins.sol";
import {IAsyncVault, Bucket, Contribution} from "../../../../src/vaults/interfaces/IAsyncVault.sol";

/// @notice The vaults' claimable ledgers against the value flow ghosts, exactly.
/// @dev    `property_sum_of_shares_received` and `property_sum_of_assets_received` bound what claims paid from above
///         (`claimed <= owed`). These pin the other side too: what the investors can still claim is what settlement
///         made claimable less what claims paid, so a ledger that loses a unit, or one a claim does not shrink by what
///         it paid, fails the next time any property runs and not only when a full exit happens to expose it.
///         `ghost_*Owed` is what the claimable views gained (a fill or a cancellation, or a fold or a request
///         surfacing a settled slice), `ghost_*Claimed` what the claimers' balances gained, so the two sides are
///         measured independently of the vault's own ledger arithmetic. Every handler that settles, folds, requests or
///         claims in a pool A vault records its part, the claim handlers also check each claim shrinks the ledger by
///         what it paid (`_ledgerMoved`), so a ledger that drifts breaks this the call it drifts.
abstract contract ClaimLedgerProperties is ActorClaimProperties {
    /// @dev Per vault, over the actors who can hold a ledger: the shares claimable on the deposit side (the filled
    ///      ones and the refunded ones of a cancelled redemption) are exactly the shares owed less the shares paid, and
    ///      the assets claimable on the redeem side (the filled ones and the refunded ones of a cancelled deposit)
    ///      exactly the assets owed less the assets paid. No tolerance: a fold credits the slice it is shown and a
    ///      claim takes the amount it returns from the ledger, both integers, so the pro-rata roundings of the
    ///      conversions move value between the ledger's own counters, never between the ledger and these totals.
    function property_claimableMatchesOwedLessClaimed() public {
        for (uint8 v; v < vaults.length; v++) {
            address vault = address(vaults[v]);
            (uint256 shares, uint256 assets) = _claimable(v);
            eq(shares + ghost_sharesClaimed[vault], ghost_sharesOwed[vault], "claimable shares != owed - claimed");
            eq(assets + ghost_assetsClaimed[vault], ghost_assetsOwed[vault], "claimable assets != owed - claimed");
        }
    }

    /// @dev A bucket's denominator is its contributions, over the actors who can hold one: they never add up past the
    ///      total, and while anything is outstanding none has been closed out, so they add up to it exactly and their
    ///      pending views cover what is outstanding. No contribution has folded a settlement its bucket has not had.
    ///      The sampled vault per call.
    function property_bucketsAreTheirContributions() public {
        IAsyncVault vault = vaults[sampledVault];
        for (uint256 i; i < reqs.length; i++) {
            if (reqs[i].vault != sampledVault) continue;
            uint96 localId = uint96(reqs[i].requestId);
            Bucket memory b = vault.bucket(localId);
            uint256 sum;
            uint256 pending;
            for (uint256 a; a < actors.length; a++) {
                Contribution memory c = vault.contribution(localId, actors[a]);
                sum += c.amount;
                if (c.amount != 0) {
                    lte(c.foldedSettlements, b.settlements, "a contribution folded a settlement its bucket has not had");
                }
                pending += b.isDeposit
                    ? vault.pendingDepositRequest(reqs[i].requestId, actors[a])
                    : vault.pendingRedeemRequest(reqs[i].requestId, actors[a]);
            }
            lte(sum, b.total, "a bucket's contributions add up past its total");
            uint128 outstanding = BucketReference.outstanding(b);
            if (outstanding == 0) continue;
            eq(sum, b.total, "an open bucket's contributions are not its total");
            gte(pending, outstanding, "an open bucket's pending views fall short of what is outstanding");
        }
    }

    /// @dev A window vault's buckets follow their window: each has a key; one not yet sent holds all of it as queued,
    ///      with nothing settled; one sent was sent in full once its window had closed; and while a window is open the
    ///      hub holds no order for it. A retired bucket reads empty and is skipped.
    function property_windowsFollowTheirLifecycle() public {
        uint8[2] memory windowed = [1, 4];
        for (uint256 w; w < windowed.length; w++) {
            IAsyncVault vault = vaults[windowed[w]];
            IRequestPolicy policy = vault.requestPolicy();
            if (address(policy) != address(perPeriodPolicy) && address(policy) != address(noticePolicy)) continue;
            for (uint256 i; i < reqs.length; i++) {
                if (reqs[i].vault == windowed[w]) _windowLifecycle(vault, policy, reqs[i]);
            }
        }
    }

    /// @dev The ERC-7540 request views read the unit the ledger does not keep (deposit assets, redeem shares), which a
    ///      claim takes only beside the ledger's own: a controller with no share claimable has no deposit assets
    ///      claimable, and one with no asset claimable no redeem shares. A claim between two folds of a slice can
    ///      leave the ledger holding the other unit alone, and a view that reported it promised a claim that reverts.
    ///      Refunds count in `claimableMint`/`claimableWithdraw` only, so it is an implication, not an equivalence.
    function property_claimableRequestsNeedTheLedgerUnit() public {
        for (uint8 v; v < vaults.length; v++) {
            for (uint256 a; a < actors.length; a++) {
                address actor = actors[a];
                t(
                    vaults[v].claimableDepositRequest(0, actor) == 0 || vaults[v].claimableMint(actor) != 0,
                    "deposit assets claimable with no share claimable"
                );
                t(
                    vaults[v].claimableRedeemRequest(0, actor) == 0 || vaults[v].claimableWithdraw(actor) != 0,
                    "redeem shares claimable with no asset claimable"
                );
            }
        }
    }

    function _windowLifecycle(IAsyncVault vault, IRequestPolicy policy, Req memory r) internal {
        uint96 localId = uint96(r.requestId);
        Bucket memory b = vault.bucket(localId);
        if (b.total == 0) return;
        bytes32 key = vault.keyOf(localId);
        t(key != 0, "a window's bucket has no key");
        bool closed = policy.isClosed(address(vault), key);
        if (b.flushed) {
            eq(b.queued, 0, "a sent window kept part of it queued");
            t(closed, "a window was sent before it closed");
        } else {
            eq(b.queued, b.total, "an unsent window does not hold all of it as queued");
            t(
                b.settlements == 0 && b.fulfilledAssets == 0 && b.fulfilledShares == 0 && b.cancelledGross == 0,
                "an unsent window was settled"
            );
        }
        if (closed) return;
        RequestId rid = RequestId.wrap(r.requestId);
        uint128 order = r.isDeposit
            ? orderBook.depositOrders(poolA, scA, usdcId, rid)
            : orderBook.redeemOrders(poolA, scA, usdcId, rid);
        eq(order, 0, "the hub holds an order for an open window");
    }

    /// @dev Counts what a claim made through a path that does not measure it itself paid to `who`: the shares and
    ///      assets its balances gained since `sharesBefore` and `assetsBefore`. `who` is the controller whose ledger the
    ///      claim drew on, and the receiver.
    function _countClaimed(address vault, address who, uint256 sharesBefore, uint256 assetsBefore) internal {
        _addClaimed(
            vault, who, _floorSub(shareA.balanceOf(who), sharesBefore), _floorSub(usdc.balanceOf(who), assetsBefore)
        );
    }
}
