// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.5.0;

import {IRecoverable} from "../../../misc/interfaces/IRecoverable.sol";

import {PoolId} from "../../../core/types/PoolId.sol";
import {IManagerCallFromHub} from "../../../core/utils/interfaces/IManagerCall.sol";

import {ILiquidityRoute} from "../../policies/interfaces/IVaultPlugins.sol";

/// @notice The subset of `GroveBasin` (`grove-labs/grove-basin`) this route calls.
/// @dev    Its shares are kept per holder and `withdraw` and `previewWithdraw` redeem the caller's, so the route
///         redeems only the position deposited for it. Any number of addresses hold `LIQUIDITY_PROVIDER_ROLE`, which
///         lets them `deposit` for any receiver the basin allows the asset for; `withdraw` takes no role, only
///         `lpAssetAllowed` for the caller and asset.
interface IGroveBasinLike {
    function withdraw(address asset, address receiver, uint256 maxAssetsToWithdraw)
        external
        returns (uint256 assetsWithdrawn);
    function previewWithdraw(address asset, uint256 maxAssetsToWithdraw)
        external
        view
        returns (uint256 sharesToBurn, uint256 assetsWithdrawn);
    function lpAssetAllowed(address provider, address asset) external view returns (bool);
}

/// @notice A vault's credit line with the venue, in two slots: the two limits together, then what is owed.
struct CreditLine {
    uint128 limit;
    uint128 credit;
    uint128 receivable;
}

/// @notice Liquidity route drawing on a Grove Basin, under a credit line both the pool and the basin's
///         liquidity provider agree to. Every draw deposits as many liability accounting tokens
///         (`AccountingToken`, id `liabilityId(vault)`) into the vault's share class in the pool's
///         escrow, and every repayment withdraws and burns them, so the debt moves the pool's balance
///         sheet in the same transaction as the cash. The route must be a spoke manager and an
///         accounting token minter of each drawing pool, and each vault's liability token a registered
///         spoke asset; without them `available` is zero and draws revert. The basin must allow the route
///         each vault's asset (`lpAssetAllowed`, set by its `setLiquidityProvider`); the route needs no basin
///         role. Each route serves one liquidity provider, fixed at construction: a basin with several
///         providers takes a route per provider, so no route's position mixes two providers' deposits.
interface IBasinLiquidityRoute is ILiquidityRoute, IManagerCallFromHub, IRecoverable {
    /// @notice What a `fromHub` payload sets. The payload is `abi.encode(ConfigKind, address vault, bytes args)`, the
    ///         shape the other vault-scoped plugins take.
    enum ConfigKind {
        /// @dev `args` is `abi.encode(uint128 limit)`: the vault's line, see {limit}.
        Limit
    }

    event SetLimit(PoolId indexed poolId, address indexed vault, uint128 limit);
    event SetCredit(PoolId indexed poolId, address indexed vault, uint128 credit);
    event BasinProvided(PoolId indexed poolId, address indexed vault, uint128 assets);
    event BasinRepaid(PoolId indexed poolId, address indexed vault, address indexed from, uint128 assets);
    event BasinLiabilityLeftBooked(PoolId indexed poolId, address indexed vault, uint128 assets);
    event BasinLiquidityWithdrawn(address indexed asset, address indexed liquidityProvider, uint256 assets);

    /// @notice Only the vault itself may draw on its line.
    error NotVault();

    /// @notice Only the Envoy may set a vault's limit.
    error NotEnvoy();

    /// @notice The vault is not one of the configuring pool's vaults.
    error WrongPool();

    /// @notice The caller is not a spoke manager of the vault's pool.
    error NotManager();

    /// @notice The draw exceeds the vault's remaining line.
    error ExceedsLimit();

    /// @notice Setting a limit takes no native value.
    error UnexpectedValue();

    /// @notice A `fromHub` payload names a configuration kind this contract does not handle.
    error UnknownConfigKind();

    /// @notice Only the route's liquidity provider may set a vault's credit or withdraw the route's liquidity.
    error NotLiquidityProvider();

    /// @notice The basin delivered less than the draw asked for.
    error InsufficientLiquidity();

    /// @notice Sets the credit the route's liquidity provider extends to a vault: the most the vault
    ///         may have drawn and not yet repaid. Zero withdraws it. Callable by the liquidity provider
    ///         only, so the provider whose deposit is drawn consents to every pool that draws on it.
    function setCredit(address vault, uint128 credit) external;

    /// @notice Withdraws up to `assets` of `asset` from the route's basin position to the liquidity provider, who
    ///         funds the route with `basin.deposit(asset, route, assets)`. Callable by the liquidity provider only.
    /// @dev    A draw leaves the basin when it is made and its repayment is paid to the provider directly, so no pool
    ///         has a claim on the position, and this pays all of it to the provider. The basin lets any holder of
    ///         its liquidity provider role deposit for the route, and that deposit too is this provider's to withdraw:
    ///         another provider funds a route of its own.
    function withdrawLiquidity(address asset, uint256 assets) external;

    /// @notice Repays drawn liquidity to the route's liquidity provider, reducing the vault's
    ///         receivable and withdrawing the matching liability from the pool's escrow. The payer is
    ///         the caller, which must be a spoke manager of the vault's pool. What the route
    ///         cannot withdraw (its manager or minter role revoked, or the escrow's liability balance
    ///         short of the receivable before the repayment) stays booked and is reported by
    ///         `BasinLiabilityLeftBooked`; the repayment still lands.
    /// @dev    It withdraws only what the vault's share class holds under `liabilityId(vault)` beyond the receivable
    ///         left after the repayment. A booking another manager moved out of the share class is so counted as the
    ///         oldest debt, repaid first and left for the pool to clear wherever it went, while a later draw's
    ///         booking stays in the share class beside the debt it books.
    function repay(address vault, uint128 assets) external;

    /// @notice The most a vault's pool lets it owe the venue. Set through the Envoy (`fromHub`, payload
    ///         `abi.encode(ConfigKind.Limit, address vault, abi.encode(uint128 limit))`); zero disables the vault.
    /// @dev    The route cannot see the hub, so a pool sets a vault's first nonzero limit only after its hub has
    ///         initialized `liabilityId(vault)` as a liability holding of the vault's share class. A draw made
    ///         before that reaches the hub as an amount without value, and NAV overstates by it until the holding is
    ///         initialized.
    function limit(address vault) external view returns (uint128);

    /// @notice The basin liquidity provider this route serves, fixed at construction: it sets each vault's credit,
    ///         funds and withdraws the route's basin position, and is paid every repayment. Another holder of the
    ///         basin's `LIQUIDITY_PROVIDER_ROLE` has no say over this route.
    function liquidityProvider() external view returns (address);

    /// @notice The most the venue lets a vault owe it, set by the liquidity provider.
    function credit(address vault) external view returns (uint128);

    /// @notice Drawn and not yet repaid.
    function receivable(address vault) external view returns (uint128);

    /// @notice The `AccountingToken` id a vault's draws are booked under: `toTokenId(pool, asset, true)` with a
    ///         30-bit tag of this route and the vault hashed into the bits `AccountingToken` reads neither pool nor
    ///         asset from. No other minter derives it through `toTokenId`, but minting rights are per pool, so any
    ///         minter of the pool can still mint or burn it. Two vaults of one pool, share class and asset share
    ///         the id only on a tag collision, 2^-30 per pair, which only the pool's manager, choosing its vaults'
    ///         addresses, could grind for. The pool registers it as a spoke asset and a liability holding of the
    ///         vault's share class once per vault, after the vault is linked. Reverts `UnknownVault` until then:
    ///         `DeployAndLink` registers and links a vault in one step, so a vault `VaultFactory.deploy` put up ahead
    ///         of it has no pool or asset in the registry to derive the id from. An `Unlink` keeps the id.
    function liabilityId(address vault) external view returns (uint256);

    /// @notice The venue's liquidity bounded by the vault's remaining line; not a reservation.
    /// @dev    A venue whose quote reverts or answers short reads as no liquidity, and so do a pool the draw's debt
    ///         could not be booked in and a basin that does not allow the route the vault's asset.
    function available(address vault) external view override returns (uint128 assets);
}
