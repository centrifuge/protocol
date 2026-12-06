// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Access} from "./interfaces/IShareTokenHook.sol";

import {Role} from "../interfaces/IRoleHook.sol";

/// @title  HookPolicies
/// @notice The flavors a `ShareTokenHook` is deployed as. A flavor is written as a `Policy` and encoded into the mask
///         the hook stores, two bits per role at twice the role's index in `Role`. `Refund` has no field: refusing
///         it would trap money the investor put in (see `IRoleHook`), so every flavor admits anyone to it and only a
///         freeze refuses it.
library HookPolicies {
    /// @notice What each role asks, one field per `Role` but `Refund`. Which accounts count as members is set out on
    ///         `Access.Members`.
    /// @param entry Who takes shares, or a position that turns into shares.
    /// @param transfer Who takes shares from another holder, in a plain or cross-chain transfer.
    /// @param exit Who leaves the pool: gives up shares, or a position, to be redeemed.
    /// @param burn Who burns shares outside a redemption.
    /// @param payout Who receives the proceeds of a redemption.
    struct Policy {
        Access entry;
        Access transfer;
        Access exit;
        Access burn;
        Access payout;
    }

    uint8 private constant BITS_PER_ROLE = 2;
    uint16 private constant FIELD_MASK = 3;
    /// @dev The roles with a field: every role before `Refund`
    uint8 private constant FIELDS = 5;

    /// @notice The mask a hook stores. A role without a field in it reads as `Access.Nobody`.
    function encode(Policy memory policy) internal pure returns (uint16) {
        return _field(policy.entry, Role.Entry) | _field(policy.transfer, Role.Transfer)
            | _field(policy.exit, Role.Exit) | _field(policy.burn, Role.Burn) | _field(policy.payout, Role.Payout);
    }

    /// @notice What `role` asks under `mask`. `Refund` admits anyone.
    function access(uint16 mask, Role role) internal pure returns (Access) {
        if (role == Role.Refund) return Access.Anyone;
        return Access((mask >> (uint8(role) * BITS_PER_ROLE)) & FIELD_MASK);
    }

    /// @notice Whether every field of `mask` is an `Access` and no bits sit above the last field.
    function isValid(uint16 mask) internal pure returns (bool) {
        if (uint256(mask) >> (FIELDS * BITS_PER_ROLE) != 0) return false;
        for (uint8 i; i < FIELDS; i++) {
            if (((mask >> (i * BITS_PER_ROLE)) & FIELD_MASK) > uint8(type(Access).max)) return false;
        }
        return true;
    }

    /// @notice Only the freeze bit gates anything.
    function freezeOnly() internal pure returns (uint16) {
        return encode(
            Policy({
                entry: Access.Anyone,
                transfer: Access.Anyone,
                exit: Access.Anyone,
                burn: Access.Anyone,
                payout: Access.Anyone
            })
        );
    }

    /// @notice Members only exit.
    function redemptionRestrictions() internal pure returns (uint16) {
        return encode(
            Policy({
                entry: Access.Anyone,
                transfer: Access.Anyone,
                exit: Access.Members,
                burn: Access.Anyone,
                payout: Access.Anyone
            })
        );
    }

    /// @notice Members only enter or exit the pool, and holders transfer freely among themselves.
    function freelyTransferable() internal pure returns (uint16) {
        return encode(
            Policy({
                entry: Access.Members,
                transfer: Access.Anyone,
                exit: Access.Members,
                burn: Access.Members,
                payout: Access.Members
            })
        );
    }

    /// @notice Members only hold, transfer, exit and are paid. A burn needs no membership.
    function fullRestrictions() internal pure returns (uint16) {
        return encode(
            Policy({
                entry: Access.Members,
                transfer: Access.Members,
                exit: Access.Members,
                burn: Access.Anyone,
                payout: Access.Members
            })
        );
    }

    /// @notice Members deposit, and nothing leaves: no transfer, however it is whitelisted, and no redemption request.
    ///         A redemption requested before the switch is still filled and paid to a member, so switching a token to
    ///         this flavor does not strand proceeds. A burn needs no membership, as under `fullRestrictions`.
    function depositOnly() internal pure returns (uint16) {
        return encode(
            Policy({
                entry: Access.Members,
                transfer: Access.Nobody,
                exit: Access.Nobody,
                burn: Access.Anyone,
                payout: Access.Members
            })
        );
    }

    function _field(Access asked, Role role) private pure returns (uint16) {
        return uint16(uint8(asked)) << (uint8(role) * BITS_PER_ROLE);
    }
}
