// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {HubTargets} from "./HubTargets.sol";
import {VaultTargets} from "./VaultTargets.sol";

import {D18} from "../../../../src/misc/types/D18.sol";

import {IAsyncVault} from "../../../../src/vaults/interfaces/IAsyncVault.sol";

import {vm} from "@chimera/Hevm.sol";
import {OpType} from "../BeforeAfter.sol";

/// @notice Whole request lifecycles in one call: request, close the window and flush, settle or cancel,
///         then claim. Single-step handlers reach a claim only when a fuzzer happens to line up a request,
///         its settlement and a claim by the same controller on the same vault; these make every call
///         end in one, so claims, folds and refunds are exercised in proportion to the requests made.
/// @dev    Each step goes through the same internals as its single-step handler, so the inline checks and
///         ghost updates are the same, and a full claim after a settlement is asserted to go through.
///         Time only moves to close a per-period window, which moves no price.
abstract contract FlowTargets is VaultTargets, HubTargets {
    /// @dev The vault whose windows run under a notice.
    uint8 internal constant PER_PERIOD_VAULT = 1;

    /// @dev The most windows of one side of `PER_PERIOD_VAULT` seen open at once with requests in them.
    uint256 internal ghost_widestNotice;

    /// @dev Deposit request, settled in full or in part, then claimed in full or in part.
    function flow_deposit(uint256 actorSeed, uint256 vaultSeed, uint256 amount, uint256 fillSeed)
        public
        updateGhosts(OpType.MANAGER)
    {
        address actor = _unfrozen(actorSeed);
        uint256 balance = usdc.balanceOf(actor);
        if (balance < _dust(true)) return;
        _flowEnd(
            "flow_deposit",
            _depositCycle(actor, _vaultIndex(vaultSeed), between(amount, _dust(true), balance), fillSeed)
        );
    }

    /// @dev Redeem request, settled in full or in part, then claimed in full or in part.
    function flow_redeem(uint256 actorSeed, uint256 vaultSeed, uint256 shares, uint256 fillSeed)
        public
        updateGhosts(OpType.MANAGER)
    {
        address actor = _liquidHolder(actorSeed);
        uint256 balance = shareA.balanceOf(actor);
        if (frozen[actor] || balance < _dust(false)) return;
        uint8 v = _vaultIndex(vaultSeed);
        (bool requested, uint256 requestId) = _requestRedeem(actor, actor, v, between(shares, _dust(false), balance));
        _flowEnd(
            "flow_redeem",
            requested && _settle(Req(v, requestId, false), fillSeed) && _claimAll(vaults[v], actor, fillSeed)
        );
    }

    /// @dev A request cancelled by the manager, then its refund claimed: a cancelled deposit comes back as
    ///      assets on the redeem side, a cancelled redemption as shares on the deposit side.
    function flow_cancel(uint256 actorSeed, uint256 vaultSeed, uint256 amount, uint256 cancelSeed, bool isDeposit)
        public
        updateGhosts(OpType.MANAGER)
    {
        address actor = isDeposit ? _unfrozen(actorSeed) : _liquidHolder(actorSeed);
        uint256 balance = isDeposit ? usdc.balanceOf(actor) : shareA.balanceOf(actor);
        if (frozen[actor] || balance == 0) return;
        uint8 v = _vaultIndex(vaultSeed);
        (bool requested, uint256 requestId) = isDeposit
            ? _requestDeposit(actor, actor, v, between(amount, 1, balance))
            : _requestRedeem(actor, actor, v, between(amount, 1, balance));
        if (!requested) return _flowEnd("flow_cancel", false);

        Req memory r = Req(v, requestId, isDeposit);
        if (!_flushQueued(r)) return _flowEnd("flow_cancel", false);
        uint128 outstanding = _outstanding(r);
        if (outstanding == 0) return _flowEnd("flow_cancel", false);
        uint128 gross = cancelSeed % 3 == 0 ? uint128(between(cancelSeed, 1, outstanding)) : outstanding;
        _flowEnd("flow_cancel", _cancel(r, gross) && _claimAll(vaults[v], actor, cancelSeed));
    }

    /// @dev Every free actor joins one per-period window, which closes, is flushed and settled in one or
    ///      two parts, then each contributor folds its slice and claims it.
    function flow_sharedWindow(uint256 amountSeed, uint256 fillSeed, bool isDeposit)
        public
        updateGhosts(OpType.MANAGER)
    {
        // One sibling check, on the first request: a second costs about 2.4M late in a run, which the per-call checks need
        siblingBudget = 1;
        uint256 windowId;
        for (uint256 i; i < actors.length; i++) {
            address actor = actors[i];
            uint256 balance = isDeposit ? usdc.balanceOf(actor) : shareA.balanceOf(actor);
            if (frozen[actor] || balance < _dust(isDeposit)) continue;
            uint256 amount = between(uint256(keccak256(abi.encode(amountSeed, i))), _dust(isDeposit), balance);
            (bool requested, uint256 requestId) = isDeposit
                ? _requestDeposit(actor, actor, PER_PERIOD_VAULT, amount)
                : _requestRedeem(actor, actor, PER_PERIOD_VAULT, amount);
            if (requested) windowId = requestId;
        }
        if (windowId == 0) return;

        Req memory r = Req(PER_PERIOD_VAULT, windowId, isDeposit);
        uint96 localId = uint96(windowId);
        bool settled = _settle(r, fillSeed);
        if (settled && fillSeed % 2 == 0 && _outstanding(r) >= _dust(isDeposit)) _fulfill(r, _outstanding(r));

        IAsyncVault vault = vaults[PER_PERIOD_VAULT];
        bool claimed = settled;
        for (uint256 i; i < actors.length; i++) {
            if (vault.contribution(localId, actors[i]).amount == 0) continue;
            _foldOne(PER_PERIOD_VAULT, localId, actors[i]);
            if (!frozen[actors[i]]) claimed = _claimAll(vault, actors[i], fillSeed + i) && claimed;
        }
        _flowEnd("flow_sharedWindow", claimed);
    }

    /// @dev A keeper sends every closed window of `PER_PERIOD_VAULT` that still holds requests. Under a notice a new
    ///      window does not send the one before, which may still be open, so a closed one waits for a keeper; each must
    ///      go through.
    function keeper_flushNoticeWindows() public updateGhosts(OpType.USER) {
        address vault = address(vaults[PER_PERIOD_VAULT]);
        if (vaultRevoked[vault] || vaultUnlinked[vault]) return;
        uint256[2] memory open;
        for (uint256 i; i < reqs.length; i++) {
            Req memory r = reqs[i];
            if (r.vault != PER_PERIOD_VAULT || vaults[PER_PERIOD_VAULT].bucket(uint96(r.requestId)).queued == 0) {
                continue;
            }
            if (_isClosed(r)) t(_flush(r), "a closed notice window could not be flushed");
            else open[r.isDeposit ? 0 : 1]++;
        }
        uint256 widest = open[0] > open[1] ? open[0] : open[1];
        if (widest > ghost_widestNotice) ghost_widestNotice = widest;
        _ok("keeper_flushNoticeWindows");
    }

    /// @dev Into one lane and out through the other, on an instant vault, while the oracle quotes the hub's own prices:
    ///      an instant deposit redeemed by an async request, or an async deposit redeemed instantly. Both lanes price at
    ///      the same pair, both round against the investor and both charge fees, so the round trip gives the investor
    ///      back no more than it put in. Out of scope when the prices differ (a lagging oracle), so that is not tried.
    function flow_crossLaneRoundTrip(uint256 actorSeed, bool basinVault, uint256 amount, bool instantIn)
        public
        updateGhosts(OpType.MANAGER)
    {
        uint8 v = basinVault ? 3 : 2;
        IAsyncVault vault = vaults[v];
        address actor = _instantActor(actorSeed, vault, true);
        if (frozen[actor] || !_healthy(vault, actor) || _inAsync(vault, actor, true) || _inAsync(vault, actor, false)) {
            return;
        }
        if (!_lanesPriceAlike()) return;
        uint256 assetsBefore = usdc.balanceOf(actor);
        uint256 sharesBefore = shareA.balanceOf(actor);
        uint256 cap = instantIn ? _min(vault.maxDeposit(actor), assetsBefore) : assetsBefore;
        if (cap < _dust(true)) return;
        amount = between(amount, _dust(true), cap);

        bool done = instantIn ? _instantThenAsync(v, actor, amount) : _asyncThenInstant(v, actor, amount);
        if (!done) return _reverted("flow_crossLaneRoundTrip");
        eq(shareA.balanceOf(actor), sharesBefore, "a round trip across the lanes left shares behind");
        lte(usdc.balanceOf(actor), assetsBefore, "a round trip across the lanes paid back more than it took in");
        _ok("flow_crossLaneRoundTrip");
    }

    function _instantThenAsync(uint8 v, address actor, uint256 amount) internal returns (bool) {
        uint256 held = shareA.balanceOf(actor);
        if (!_instantTrade(vaults[v], actor, amount, false, true)) return false;
        uint256 shares = shareA.balanceOf(actor) - held;
        if (shares == 0) return false;
        (bool requested, uint256 requestId) = _requestRedeem(actor, actor, v, shares);
        return requested && _settleWhole(Req(v, requestId, false)) && _claimAll(vaults[v], actor, 1);
    }

    function _asyncThenInstant(uint8 v, address actor, uint256 amount) internal returns (bool) {
        uint256 held = shareA.balanceOf(actor);
        (bool requested, uint256 requestId) = _requestDeposit(actor, actor, v, amount);
        if (!requested || !_settleWhole(Req(v, requestId, true)) || !_claimAll(vaults[v], actor, 1)) return false;
        uint256 shares = shareA.balanceOf(actor) - held;
        if (shares == 0 || vaults[v].maxRedeem(actor) < shares) return false;
        return _instantTrade(vaults[v], actor, shares, false, false);
    }

    /// @dev The whole order filled at once, so every share the round trip made is answered.
    function _settleWhole(Req memory r) internal returns (bool) {
        if (!_flushQueued(r)) return false;
        uint128 outstanding = _outstanding(r);
        return outstanding >= _dust(r.isDeposit) && _fulfill(r, outstanding) && _outstanding(r) == 0;
    }

    /// @dev The oracle vouches for the pair and it is the hub's own, neither price zero.
    function _lanesPriceAlike() internal view returns (bool) {
        (D18 ppa, D18 pps, bool valid) = spokeOracle.prices(poolA, scA, usdcId);
        (D18 hubPps,) = shareClassManager.pricePoolPerShare(poolA, scA);
        return valid && !ppa.isZero() && !pps.isZero() && ppa.raw() == hub.pricePoolPerAsset(poolA, scA, usdcId).raw()
            && pps.raw() == hubPps.raw();
    }

    //----------------------------------------------------------------------------------------------
    // Steps
    //----------------------------------------------------------------------------------------------

    function _depositCycle(address actor, uint8 v, uint256 amount, uint256 fillSeed) internal returns (bool) {
        (bool requested, uint256 requestId) = _requestDeposit(actor, actor, v, amount);
        return requested && _settle(Req(v, requestId, true), fillSeed) && _claimAll(vaults[v], actor, fillSeed);
    }

    /// @dev Flushes what is queued, then fills the hub order in full, or in part for one seed in three.
    function _settle(Req memory r, uint256 fillSeed) internal returns (bool) {
        if (!_flushQueued(r)) return false;
        uint128 outstanding = _outstanding(r);
        uint128 dust = _dust(r.isDeposit);
        if (outstanding < dust) return false;
        // A part fill leaves at least the dust, which only a cancellation could otherwise clear
        bool part = fillSeed % 3 == 0 && outstanding >= 2 * dust;
        return _fulfill(r, part ? uint128(between(fillSeed, dust, outstanding - dust)) : outstanding);
    }

    /// @dev A per-period window is closed by moving past its end; the other policies flush on request.
    function _flushQueued(Req memory r) internal returns (bool) {
        if (vaults[r.vault].bucket(uint96(r.requestId)).queued == 0) return true;
        _closeWindow(r);
        return _flush(r);
    }

    /// @dev Moves to the next hour until the request's window has closed. A notice puts a request up to two windows
    ///      ahead, and an offset moves each close past the hour, so one move is not always enough.
    function _closeWindow(Req memory r) internal {
        for (uint256 i; i < 4 && !_isClosed(r); i++) {
            vm.warp((block.timestamp / PERIOD + 1) * PERIOD);
        }
    }

    /// @dev Claims what the controller's ledger holds on each side: in full, which must go through, or for
    ///      one seed in four a part of it in the other unit.
    function _claimAll(IAsyncVault vault, address actor, uint256 seed) internal returns (bool claimed) {
        uint256 maxMint = vault.claimableMint(actor);
        uint256 maxWithdraw = vault.claimableWithdraw(actor);
        if (maxMint != 0) claimed = _claimSide(vault, actor, maxMint, true, seed);
        if (maxWithdraw != 0) claimed = _claimSide(vault, actor, maxWithdraw, false, seed) || claimed;
    }

    function _claimSide(IAsyncVault vault, address actor, uint256 max, bool isDeposit, uint256 seed)
        internal
        returns (bool)
    {
        uint256 converted = seed % 4 != 0 ? 0 : isDeposit ? vault.maxDeposit(actor) : vault.maxRedeem(actor);
        uint256 filled = converted == 0 ? 0 : _filledSide(vault, actor, converted, isDeposit);
        if (filled == 0) {
            return
                isDeposit ? _claimDeposit(vault, actor, max, true, true) : _claimRedeem(vault, actor, max, false, true);
        }
        // At least what converts to one unit of the filled side, or the part claim buys nothing and reverts. `max`
        // also counts the refunds, which the claim does not convert against
        uint256 amount = between(seed, (converted + filled - 1) / filled, converted);
        return
            isDeposit
                ? _claimDeposit(vault, actor, amount, false, false)
                : _claimRedeem(vault, actor, amount, true, false);
    }

    /// @dev The filled side of the controller's ledger, without its refunds: what claiming all of `converted` pays,
    ///      as the controller's own preview quotes it. A fully-async vault quotes no one, and its views count the refunds
    ///      in, so there it is read from storage; zero, so the whole ledger is claimed, while the views count a slice
    ///      storage does not hold yet.
    function _filledSide(IAsyncVault vault, address actor, uint256 converted, bool isDeposit)
        internal
        returns (uint256)
    {
        if (address(vault.instantPolicy()) == address(0)) return _storedFill(vault, actor, isDeposit);
        vm.prank(actor);
        return isDeposit ? vault.previewDeposit(converted) : vault.previewRedeem(converted);
    }

    /// @dev `depositShares` is the low half of the first ledger slot and `redeemAssets` of the second; `refundShares`
    ///      and `refundAssets` are the halves of the third.
    function _storedFill(IAsyncVault vault, address actor, bool isDeposit) internal returns (uint256 filled) {
        bytes32 base = keccak256(abi.encode(actor, INVESTMENTS_SLOT));
        filled = uint128(uint256(vm.load(address(vault), isDeposit ? base : bytes32(uint256(base) + 1))));
        uint256 refunds = uint256(vm.load(address(vault), bytes32(uint256(base) + 2)));
        uint256 refund = isDeposit ? uint128(refunds) : refunds >> 128;
        uint256 claimable = isDeposit ? vault.claimableMint(actor) : vault.claimableWithdraw(actor);
        if (filled + refund != claimable) return 0;
    }

    function _foldOne(uint8 v, uint96 localId, address controller) internal {
        uint256[10] memory before = _beforeFold(v);
        uint256 gas0 = gasleft();
        try vaults[v].foldRequest(localId, controller) {
            _boundGas(gas0 - gasleft(), "a fold cost more gas than the ceiling");
            _noteSurfaced(v, before);
            _ok("vault_fold");
        } catch {
            _boundGas(gas0 - gasleft(), "a refused fold cost more gas than the ceiling");
            _reverted("vault_fold");
        }
    }

    /// @dev Counts the flow, and separately those that completed while the oracle refused the price: the
    ///      async lane must not depend on it.
    function _flowEnd(bytes32 action, bool completed) internal {
        if (!completed) return _reverted(action);
        _ok(action);
        if (!_oracleValid()) _ok("async_onInvalidPrice");
    }
}
