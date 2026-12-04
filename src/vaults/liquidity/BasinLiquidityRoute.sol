// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {CreditLine, IBasinLiquidityRoute, IGroveBasinLike} from "./interfaces/IBasinLiquidityRoute.sol";

import {Auth} from "../../misc/Auth.sol";
import {Recoverable} from "../../misc/Recoverable.sol";
import {IERC20} from "../../misc/interfaces/IERC20.sol";
import {MathLib} from "../../misc/libraries/MathLib.sol";
import {SafeTransferLib} from "../../misc/libraries/SafeTransferLib.sol";

import {PoolId} from "../../core/types/PoolId.sol";
import {ISpoke} from "../../core/spoke/interfaces/ISpoke.sol";
import {IManagerCallFromHub} from "../../core/utils/interfaces/IManagerCall.sol";
import {VaultDetails, ISpokeRegistry} from "../../core/spoke/interfaces/ISpokeRegistry.sol";

import {IAccountingToken} from "../../managers/spoke/interfaces/IAccountingToken.sol";

import {IVault} from "../interfaces/IVault.sol";
import {ILiquidityRoute} from "../policies/interfaces/IVaultPlugins.sol";

/// @title  Basin Liquidity Route
/// @notice Backs instant redemptions with Grove Basin liquidity: the vault draws its escrow shortfall
///         from the basin, recording a receivable the pool later `repay`s. The receivable is bounded
///         by both the pool's `limit` and the liquidity provider's `credit`, and is held in the pool's
///         escrow as liability accounting tokens, so the draw reaches the hub with its debt. One route per
///         basin and liquidity provider, so a route's basin position is one provider's alone.
contract BasinLiquidityRoute is Recoverable, IBasinLiquidityRoute {
    using MathLib for uint256;

    ISpoke public immutable spoke;
    address public immutable envoy;
    IGroveBasinLike public immutable basin;
    address public immutable liquidityProvider;
    ISpokeRegistry public immutable spokeRegistry;
    IAccountingToken public immutable accountingToken;

    mapping(address vault => CreditLine) internal _lines;

    constructor(
        IGroveBasinLike basin_,
        address liquidityProvider_,
        ISpoke spoke_,
        address envoy_,
        IAccountingToken accountingToken_,
        address root_
    ) Auth(root_) {
        basin = basin_;
        liquidityProvider = liquidityProvider_;
        spoke = spoke_;
        envoy = envoy_;
        spokeRegistry = spoke_.spokeRegistry();
        accountingToken = accountingToken_;
    }

    //----------------------------------------------------------------------------------------------
    // Administration
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IManagerCallFromHub
    function fromHub(PoolId poolId, bytes calldata payload) external payable {
        require(msg.sender == envoy, NotEnvoy());
        require(msg.value == 0, UnexpectedValue());

        (ConfigKind kind, address vault, bytes memory args) = abi.decode(payload, (ConfigKind, address, bytes));

        require(_details(vault).poolId == poolId && IVault(vault).poolId() == poolId, WrongPool());

        if (kind == ConfigKind.Limit) {
            uint128 limit_ = abi.decode(args, (uint128));
            _lines[vault].limit = limit_;
            emit SetLimit(poolId, vault, limit_);
            return;
        }
        revert UnknownConfigKind();
    }

    /// @inheritdoc IBasinLiquidityRoute
    function setCredit(address vault, uint128 credit_) external {
        require(msg.sender == liquidityProvider, NotLiquidityProvider());

        _lines[vault].credit = credit_;
        emit SetCredit(_details(vault).poolId, vault, credit_);
    }

    /// @inheritdoc IBasinLiquidityRoute
    function withdrawLiquidity(address asset, uint256 assets) external {
        require(msg.sender == liquidityProvider, NotLiquidityProvider());

        uint256 withdrawn = basin.withdraw(asset, msg.sender, assets);
        emit BasinLiquidityWithdrawn(asset, msg.sender, withdrawn);
    }

    //----------------------------------------------------------------------------------------------
    // Liquidity
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc ILiquidityRoute
    function provide(address vault, uint128 assets) external {
        require(msg.sender == vault, NotVault());
        require(assets <= _headroom(vault), ExceedsLimit());

        VaultDetails memory details = _details(vault);
        _lines[vault].receivable += assets;

        // Booked before the venue is called: the pool's balance sheet never shows the cash without the debt while the
        // venue runs.
        spoke.noteDeposit(details.poolId, details.scId, details.asset, 0, assets);
        uint256 tokenId = _liabilityId(details, vault);
        accountingToken.mint(address(this), tokenId, assets, details.scId);
        accountingToken.approve(address(spoke), tokenId, assets);
        spoke.deposit(details.poolId, details.scId, address(accountingToken), tokenId, assets);

        // Measured at the vault, whatever the venue reports.
        uint256 before = IERC20(details.asset).balanceOf(vault);
        basin.withdraw(details.asset, vault, assets);
        require(IERC20(details.asset).balanceOf(vault) >= before + assets, InsufficientLiquidity());

        emit BasinProvided(details.poolId, vault, assets);
    }

    /// @inheritdoc ILiquidityRoute
    function forward(address, uint128) external pure {}

    /// @inheritdoc IBasinLiquidityRoute
    function repay(address vault, uint128 assets) external {
        VaultDetails memory details = _details(vault);
        require(spokeRegistry.manager(details.poolId, msg.sender), NotManager());

        uint128 owed = _lines[vault].receivable - assets;
        _lines[vault].receivable = owed;

        // The provider is paid in full whatever the booking allows: a route that lost its roles, or
        // a liability another manager moved, leaves the rest for the pool to clear itself.
        uint256 tokenId = _liabilityId(details, vault);
        uint256 booked = _canBook(details.poolId, tokenId)
            ? spoke.availableBalanceOf(details.poolId, details.scId, address(accountingToken), tokenId)
            : 0;
        uint128 unbooked = MathLib.min(assets, booked > owed ? booked - owed : 0).toUint128();
        if (unbooked > 0) {
            // forgefmt: disable-next-item
            spoke.withdraw(
                details.poolId, details.scId, address(accountingToken), tokenId, address(this), unbooked
            );
            accountingToken.burn(address(this), tokenId, unbooked, details.scId);
        }
        if (unbooked < assets) emit BasinLiabilityLeftBooked(details.poolId, vault, assets - unbooked);

        SafeTransferLib.safeTransferFrom(details.asset, msg.sender, liquidityProvider, assets);

        emit BasinRepaid(details.poolId, vault, msg.sender, assets);
    }

    //----------------------------------------------------------------------------------------------
    // View methods
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IBasinLiquidityRoute
    function limit(address vault) external view returns (uint128) {
        return _lines[vault].limit;
    }

    /// @inheritdoc IBasinLiquidityRoute
    function credit(address vault) external view returns (uint128) {
        return _lines[vault].credit;
    }

    /// @inheritdoc IBasinLiquidityRoute
    function receivable(address vault) external view returns (uint128) {
        return _lines[vault].receivable;
    }

    /// @inheritdoc IBasinLiquidityRoute
    function liabilityId(address vault) external view returns (uint256) {
        VaultDetails memory details = _details(vault);
        require(details.asset != address(0), ISpokeRegistry.UnknownVault());
        return _liabilityId(details, vault);
    }

    /// @inheritdoc IBasinLiquidityRoute
    function available(address vault) external view returns (uint128 assets) {
        uint128 headroom = _headroom(vault);
        if (headroom == 0) return 0;

        VaultDetails memory details = _details(vault);
        if (!_canBook(details.poolId, _liabilityId(details, vault))) return 0;
        if (!basin.lpAssetAllowed(address(this), details.asset)) return 0;

        bytes memory data = abi.encodeCall(IGroveBasinLike.previewWithdraw, (details.asset, type(uint256).max));
        (bool success, bytes memory answer) = address(basin).staticcall(data);
        if (!success || answer.length < 64) return 0;
        (, uint256 withdrawable) = abi.decode(answer, (uint256, uint256));
        return MathLib.min(withdrawable, headroom).toUint128();
    }

    //----------------------------------------------------------------------------------------------
    // Internal methods
    //----------------------------------------------------------------------------------------------

    /// @dev The lower of the two limits, less what the vault already owes.
    function _headroom(address vault) internal view returns (uint128) {
        CreditLine memory line = _lines[vault];
        uint128 bound = MathLib.min(line.limit, line.credit).toUint128();
        return bound > line.receivable ? bound - line.receivable : 0;
    }

    /// @dev Booking takes the pool's spoke manager role, minting rights on the accounting token and the
    ///      liability token registered on the spoke. The pool's spoke policy cannot be asked in a view.
    function _canBook(PoolId poolId, uint256 tokenId) internal view returns (bool) {
        return spokeRegistry.manager(poolId, address(this)) && accountingToken.minters(poolId, address(this))
            && !spokeRegistry.assetToId(address(accountingToken), tokenId).isNull();
    }

    /// @dev Never zero in the tag bits, so never an id another minter books into by `toTokenId` alone.
    function _liabilityId(VaultDetails memory details, address vault) internal view returns (uint256) {
        uint256 tag = (uint256(keccak256(abi.encode(address(this), vault))) >> 225) | 1;
        return accountingToken.toTokenId(details.poolId, details.asset, true) | (tag << 224);
    }

    /// @dev From the registry, not the caller-chosen vault: an unknown address maps to no pool.
    function _details(address vault) internal view returns (VaultDetails memory) {
        return spokeRegistry.vaultDetails(vault);
    }
}
