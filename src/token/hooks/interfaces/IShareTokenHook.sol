// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.5.0;

import {ISpoke} from "../../../core/spoke/interfaces/ISpoke.sol";
import {IEscrowProvider} from "../../../core/spoke/factories/interfaces/IEscrowFactory.sol";

import {IRoot} from "../../../admin/interfaces/IRoot.sol";

import {IRoleHook, Role} from "../../interfaces/IRoleHook.sol";
import {ITransferHook} from "../../interfaces/ITransferHook.sol";

/// @notice Who a role admits, beyond not being frozen. `Nobody` is the zero value, so a role a mask leaves unset
///         admits no one.
enum Access {
    /// @dev No account, whether a member or not. A flavor that sets `transfer` to it also refuses an escrow as the
    ///      receiver of a plain transfer; a redeem request moves its shares by an authorized transfer, which only
    ///      `exit` gates. The issuance that fills a deposit is a mint, decided as `entry`, and a vault handing
    ///      revoked shares to the spoke is a fulfillment, so both still pass.
    Nobody,
    /// @dev A live member, or an escrow. For the roles that take or hold shares (`entry`, `transfer`) also an endorsed
    ///      contract, since it holds shares mid-flow for the protocol; the roles that leave the pool (`exit`, `burn`,
    ///      `payout`) refuse one, since an endorsed public relay would otherwise let anyone exit through it.
    Members,
    /// @dev Any account that is not frozen
    Anyone
}

/// @title  IShareTokenHook
/// @notice Interface for the base restriction hook: real ERC20 legs arrive via `ITransferHook`, and the role checks
///         of value that moves without one via `IRoleHook`.
interface IShareTokenHook is ITransferHook, IRoleHook {
    //----------------------------------------------------------------------------------------------
    // Enums
    //----------------------------------------------------------------------------------------------

    enum TrustedCall {
        UpdateHookManager
    }

    /// @notice What a share movement is, read off its endpoints in this order of precedence.
    enum Kind {
        /// @dev A mint to anyone but the cross-chain source: a holder, a vault's instant issuance, or an escrow, the
        ///      issuance that fills a deposit
        Mint,
        /// @dev Shares leaving an escrow for a holder: the delivery of a deposit claim
        Release,
        /// @dev The revocation of redeemed shares: a vault of the token's share class handing them to the spoke,
        ///      and the spoke burning them
        Fulfill,
        /// @dev A holder's shares burned directly, which no vault path does: what a ward burning a balance produces
        Burn,
        /// @dev Every other movement, including the cross-chain sends and receipts and the registrar's bridge check
        Transfer
    }

    //----------------------------------------------------------------------------------------------
    // Events
    //----------------------------------------------------------------------------------------------

    event UpdateHookManager(address indexed token, address indexed manager, bool canManage);

    //----------------------------------------------------------------------------------------------
    // Errors
    //----------------------------------------------------------------------------------------------

    error InvalidInputs();
    error InvalidHookBit();
    error UnknownTrustedCall();
    error NotEnvoy();
    error UnexpectedValue();
    error VaultCannotBeFrozen();
    error ShareTokenDoesNotExist();

    //----------------------------------------------------------------------------------------------
    // State variable getters
    //----------------------------------------------------------------------------------------------

    /// @notice The bit of a user's hook data that marks the account frozen. The hook data's layout is set out on
    ///         `ShareTokenHook`. `updateMember`, `freeze` and `unfreeze` change only the bits they own.
    function FREEZE_BIT() external view returns (uint8);

    /// @notice The flavor this hook was deployed as, encoded as in `HookPolicies`. Both the transfer check and the
    ///         role check follow it, so the two cannot disagree about who may do what. `access` reads it per role.
    function policy() external view returns (uint16);

    /// @notice Who `role` admits under this hook's flavor, beyond not being frozen.
    function access(Role role) external view returns (Access);

    /// @notice Root authority that manages ward permissions and timelocked upgrades
    function root() external view returns (IRoot);

    /// @notice Address that originates cross-chain share transfers (SpokeHandler on this chain)
    function crosschainSource() external view returns (address);

    /// @notice Manages share token and asset balances, including minting, burning, and escrow transfers
    function spoke() external view returns (ISpoke);

    /// @notice Resolves an address to the pool whose escrow it is, the source of `isEscrow`
    function escrowProvider() external view returns (IEscrowProvider);

    /// @notice Whether an address has manager permissions for a specific share token
    function manager(address token, address addr) external view returns (bool);

    //----------------------------------------------------------------------------------------------
    // Classification
    //----------------------------------------------------------------------------------------------

    /// @notice The kind of a movement of `token`'s shares from `from` to `to`
    function leg(address token, address from, address to) external view returns (Kind);

    /// @notice Whether the address is an escrow deployed by the escrow factory
    function isEscrow(address addr) external view returns (bool);

    /// @notice Whether `addr` is a linked vault whose registered pool and share class issue `token`. Such a
    ///         vault holds shares mid-revocation on every redemption, so it cannot be frozen. A vault of
    ///         another share class, including another pool's, is an ordinary account for `token`.
    function isShareClassVault(address token, address addr) external view returns (bool);
}
