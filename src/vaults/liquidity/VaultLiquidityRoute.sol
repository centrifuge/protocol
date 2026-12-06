// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {IVaultLiquidityRoute} from "./interfaces/IVaultLiquidityRoute.sol";

import {Auth} from "../../misc/Auth.sol";
import {Recoverable} from "../../misc/Recoverable.sol";
import {IERC20} from "../../misc/interfaces/IERC20.sol";
import {MathLib} from "../../misc/libraries/MathLib.sol";
import {IERC7575} from "../../misc/interfaces/IERC7575.sol";
import {SafeTransferLib} from "../../misc/libraries/SafeTransferLib.sol";

import {PoolId} from "../../core/types/PoolId.sol";
import {ISpoke} from "../../core/spoke/interfaces/ISpoke.sol";
import {IManagerCallFromHub} from "../../core/utils/interfaces/IManagerCall.sol";
import {VaultDetails, ISpokeRegistry} from "../../core/spoke/interfaces/ISpokeRegistry.sol";

import {IVault} from "../interfaces/IVault.sol";
import {IShareToken} from "../../token/interfaces/IShareToken.sol";
import {IAsyncVault, IVaultBase} from "../interfaces/IAsyncVault.sol";
import {ILiquidityRoute} from "../policies/interfaces/IVaultPlugins.sol";

/// @title  Vault Liquidity Route
/// @notice Backs a fund-of-funds vault's instant redemptions with the positions its pool holds in
///         other vaults: when the escrow falls short, it redeems underlying positions in route order
///         and pays the proceeds to the vault.
/// @dev    Setup and trust assumptions are in SPECIFICATION.md ("Vault liquidity route", "Trust in pool-chosen
///         components"). The registry decides which tokens move; what an underlying answers is
///         checked, not trusted, so a misbehaving one costs at most the position in it.
contract VaultLiquidityRoute is Recoverable, IVaultLiquidityRoute {
    using MathLib for uint256;

    /// @dev What one quote into another pool's contract may spend. An underlying is another pool's vault, whose own
    ///      route can lead back here (two pools holding each other's shares), so its gas is not bounded by anything
    ///      the routing pool chose. A quote that runs out reads as no answer, like one that reverts.
    uint256 public constant QUOTE_GAS = 400_000;

    ISpoke public immutable spoke;
    address public immutable envoy;
    ISpokeRegistry public immutable spokeRegistry;

    mapping(address vault => address[]) internal _routes;
    mapping(address underlying => mapping(address vault => bool)) public isConsented;

    constructor(ISpoke spoke_, address envoy_, address root_) Auth(root_) {
        spoke = spoke_;
        envoy = envoy_;
        spokeRegistry = spoke_.spokeRegistry();
    }

    //----------------------------------------------------------------------------------------------
    // Administration
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IManagerCallFromHub
    function fromHub(PoolId poolId, bytes calldata payload) external payable {
        require(msg.sender == envoy, NotEnvoy());
        require(msg.value == 0, UnexpectedValue());

        (ConfigKind kind, address vault, bytes memory args) = abi.decode(payload, (ConfigKind, address, bytes));

        VaultDetails memory details = _details(vault);
        require(details.poolId == poolId && IVault(vault).poolId() == poolId, WrongPool());

        if (kind == ConfigKind.Routes) return _setRoutes(vault, details, args);
        if (kind == ConfigKind.Consent) return _setConsent(poolId, vault, args);
        revert UnknownConfigKind();
    }

    //----------------------------------------------------------------------------------------------
    // Liquidity
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc ILiquidityRoute
    /// @dev Books each leg's cash right before releasing its shares, and releases every leg before calling any
    ///      underlying, so whatever runs mid-draw (a share token's transfer hook, an underlying's exit) sees the pool
    ///      at the value it started with, plus any claim the route draws on: a claim-path leg books its cash and
    ///      releases no shares, so the mid-draw value sits between the values before and after the draw.
    function provide(address vault, uint128 assets) external {
        require(msg.sender == vault, NotVault());

        VaultDetails memory details = _details(vault);
        address escrow = address(spoke.escrow(details.poolId));
        address[] memory underlying = _routes[vault];
        Leg[] memory legs = new Leg[](underlying.length);

        uint128 remaining = assets;
        for (uint256 i; i < underlying.length && remaining > 0; i++) {
            (uint256 capacity, uint128 held, address shareToken, uint256 burn) =
                _capacity(vault, details, escrow, underlying[i]);
            uint128 take = MathLib.min(remaining, capacity).toUint128();
            if (take == 0) continue;

            legs[i] = _release(details, underlying[i], shareToken, take, take == capacity, burn, held);
            if (legs[i].assets != 0) remaining -= take;
        }

        require(remaining == 0, InsufficientLiquidity());

        for (uint256 i; i < legs.length; i++) {
            if (legs[i].assets != 0) _redeem(vault, details, underlying[i], legs[i]);
        }
    }

    /// @inheritdoc ILiquidityRoute
    function forward(address, uint128) external pure {}

    //----------------------------------------------------------------------------------------------
    // View methods
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IVaultLiquidityRoute
    function routes(address vault) external view returns (address[] memory) {
        return _routes[vault];
    }

    /// @inheritdoc ILiquidityRoute
    function available(address vault) external view returns (uint128 assets) {
        VaultDetails memory details = _details(vault);

        // Releasing the pool's holdings takes the manager role, so without it nothing is drawable.
        if (!spokeRegistry.manager(details.poolId, address(this))) return 0;

        address escrow = address(spoke.escrow(details.poolId));
        address[] memory underlying = _routes[vault];

        uint256 total;
        for (uint256 i; i < underlying.length; i++) {
            (uint256 capacity,,,) = _capacity(vault, details, escrow, underlying[i]);
            total += capacity;
        }

        return MathLib.min(total, type(uint128).max).toUint128();
    }

    //----------------------------------------------------------------------------------------------
    // Internal methods
    //----------------------------------------------------------------------------------------------

    /// @dev One underlying per pool: two would count one position twice, or quote against one escrow and instant
    ///      policy, where a draw reads every quote before the first exit moves them. An underlying needs an instant
    ///      policy: without one its previews revert, so a draw could not size its burn.
    function _setRoutes(address vault, VaultDetails memory details, bytes memory args) internal {
        address[] memory underlying = abi.decode(args, (address[]));
        PoolId[] memory listed = new PoolId[](underlying.length);
        for (uint256 i; i < underlying.length; i++) {
            require(underlying[i] != vault, SelfRoute());
            VaultDetails memory route = _details(underlying[i]);
            for (uint256 j; j < i; j++) {
                require(!(listed[j] == route.poolId), DuplicateRoute());
            }
            require(route.isLinked, UnknownVault());
            require(route.asset == details.asset, AssetMismatch());
            (bool hasPolicy, uint256 policy) = _read(underlying[i], abi.encodeCall(IVaultBase.instantPolicy, ()));
            require(hasPolicy && policy != 0, NoInstantLane());
            require(isConsented[underlying[i]][vault], NotConsented());
            listed[i] = route.poolId;
        }

        _routes[vault] = underlying;
        emit SetRoutes(details.poolId, vault, underlying);
    }

    function _setConsent(PoolId poolId, address underlying, bytes memory args) internal {
        (address vault, bool allowed) = abi.decode(args, (address, bool));

        isConsented[underlying][vault] = allowed;
        emit SetConsent(poolId, vault, underlying, allowed);
    }

    /// @dev Books a leg's cash and releases the shares it burns, without calling the underlying. `burn` is the burn
    ///      quoted for the route's whole capacity there, zero on the claim path; a leg taking less is quoted anew, and
    ///      gets no leg if that quote fails or exceeds the position.
    function _release(
        VaultDetails memory details,
        address underlying,
        address shareToken,
        uint128 assets,
        bool whole,
        uint256 burn,
        uint128 held
    ) internal returns (Leg memory leg) {
        (bool quoted, uint256 shares) = whole || burn == 0
            ? (true, burn)
            : _read(underlying, abi.encodeCall(IERC7575.previewWithdraw, (assets)));
        if (!quoted || shares > held) return leg;

        // Measured here, not at the escrow a reentrant deposit into a sibling vault can fill.
        leg = Leg({
            shareToken: shareToken,
            assets: assets,
            shares: shares.toUint128(),
            sharesBefore: IERC20(shareToken).balanceOf(address(this))
        });

        // Booked before the release, whose transfer calls the share token's hook, another pool's code.
        spoke.noteDeposit(details.poolId, details.scId, details.asset, 0, assets);
        if (shares != 0) spoke.withdraw(details.poolId, details.scId, shareToken, 0, address(this), leg.shares);
    }

    /// @dev Redeems a released leg at its underlying and pays the vault.
    function _redeem(address vault, VaultDetails memory details, address underlying, Leg memory leg) internal {
        uint256 assetsBefore = IERC20(details.asset).balanceOf(address(this));

        SafeTransferLib.safeApprove(leg.shareToken, underlying, leg.shares);
        IAsyncVault(underlying).withdraw(leg.assets, address(this));
        SafeTransferLib.safeApprove(leg.shareToken, underlying, 0);

        uint256 received = IERC20(details.asset).balanceOf(address(this)) - assetsBefore;
        require(received >= leg.assets, InsufficientLiquidity());
        SafeTransferLib.safeTransfer(details.asset, vault, received);

        // Exactly what this draw released is burned. Shares that came back would have been absent from the pool's
        // holding while the underlying ran, so it could sync the pool without them. The route serves every pool, so
        // only its own release counts.
        uint256 sharesAfter = IERC20(leg.shareToken).balanceOf(address(this));
        require(sharesAfter >= leg.sharesBefore, ExcessSharesTaken());
        require(sharesAfter == leg.sharesBefore, ExcessShares());

        // Read through `_read`: what an untrusted underlying answers only colours the event.
        (, uint256 value) = _read(underlying, abi.encodeCall(IERC7575.convertToAssets, (leg.shares)));
        emit VaultRouteProvided(details.poolId, vault, underlying, leg.assets, received, leg.shares, value);
    }

    /// @dev What one route could raise: the underlying's instant capacity, bounded by what backs a draw there, and the
    ///      burn `previewWithdraw` quotes for it. Never reverts; a failed quote, or a burn above the position, reads as
    ///      zero, as a draw would skip it. A claim of the route's own puts the exit on the claim path, which burns
    ///      nothing, and is drawable up to the position's worth; otherwise the bound is `previewRedeem`, the fee-aware
    ///      inverse of `previewWithdraw`.
    function _capacity(address vault, VaultDetails memory details, address escrow, address underlying)
        internal
        view
        returns (uint256 capacity, uint128 held, address shareToken, uint256 burn)
    {
        // The registry's token, never the underlying's own `share()`, which could name any token.
        VaultDetails memory route = _details(underlying);
        if (!route.isLinked || !isConsented[underlying][vault]) return (0, 0, address(0), 0);

        shareToken = address(spokeRegistry.shareToken(route.poolId, route.scId));

        held = spoke.availableBalanceOf(details.poolId, details.scId, shareToken, 0);
        if (held == 0) return (0, 0, shareToken, 0);

        // The route holds no underlying shares until it draws, so it asks for the capacity before its balance.
        (bool quoted, uint256 instant) =
            _read(underlying, abi.encodeCall(IAsyncVault.withdrawCapacity, (address(this))));
        if (!quoted || instant == 0) return (0, held, shareToken, 0);

        // The claim is the route's, shared by every pool routing here, so each draw takes at most its own position's
        // worth. A claim draw releases nothing, so the cap is per draw, not in total.
        (, uint256 claim) = _read(underlying, abi.encodeCall(IVaultBase.claimableWithdraw, (address(this))));
        (, uint256 value) = claim != 0
            ? _read(underlying, abi.encodeCall(IERC7575.convertToAssets, (held)))
            : _read(underlying, abi.encodeCall(IERC7575.previewRedeem, (held)));

        uint256 backing = claim != 0 ? MathLib.min(claim, value) : value;

        // Bounded to what `available` and a draw hold, so a neighbour quoting the maximum cannot overflow their sum.
        capacity = MathLib.min(MathLib.min(instant, backing), type(uint128).max);
        if (claim != 0 || capacity == 0) return (capacity, held, shareToken, 0);

        // Rounded up to cover the burn.
        (bool sized, uint256 shares) = _read(underlying, abi.encodeCall(IERC7575.previewWithdraw, (capacity)));
        if (!sized || shares > held) return (0, held, shareToken, 0);

        // Asked for the most a draw releases, not the whole position, so a hook that caps a transfer's size admits
        // a partial exit. A claim releases nothing and is not asked.
        if (!_releasable(shareToken, escrow, shares)) return (0, held, shareToken, 0);
        burn = shares;
    }

    function _releasable(address shareToken, address escrow, uint256 shares) internal view returns (bool) {
        (bool ok, uint256 allowed) =
            _read(shareToken, abi.encodeCall(IShareToken.checkTransferRestriction, (escrow, address(this), shares)));
        return ok && allowed != 0;
    }

    /// @dev A one-word view of another pool's contract, whose revert (a paused or stale oracle) or running out of
    ///      `QUOTE_GAS` reads as no answer rather than failing the caller. Only the first word of the answer is
    ///      copied, so a target returning kilobytes cannot make the caller pay for the memory.
    function _read(address target, bytes memory data) internal view returns (bool ok, uint256 value) {
        uint256 quoteGas = QUOTE_GAS;
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let out := mload(0x40)
            success := staticcall(quoteGas, target, add(data, 0x20), mload(data), out, 0x20)
            size := returndatasize()
            word := mload(out)
        }
        ok = success && size >= 32;
        value = ok ? word : 0;
    }

    /// @dev From the registry, not the caller-chosen vault: an unknown address maps to no pool.
    function _details(address vault) internal view returns (VaultDetails memory) {
        return spokeRegistry.vaultDetails(vault);
    }
}
