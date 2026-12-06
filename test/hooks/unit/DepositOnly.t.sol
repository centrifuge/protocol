// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {MockRoot, MockShareToken} from "./ShareTokenHook.t.sol";

import {MockEscrowProvider} from "../../core/mocks/MockEscrowProvider.sol";

import {PoolId} from "../../../src/core/types/PoolId.sol";
import {ShareClassId} from "../../../src/core/types/ShareClassId.sol";

import {HookPolicies} from "../../../src/token/hooks/HookPolicies.sol";
import {ShareTokenHook} from "../../../src/token/hooks/ShareTokenHook.sol";
import {IShareTokenHook, Access} from "../../../src/token/hooks/interfaces/IShareTokenHook.sol";

import {VaultActionKind} from "../../../src/vaults/interfaces/IAsyncVault.sol";

import {MockVaultRegistry} from "../mocks/MockVaultRegistry.sol";
import {VaultAction, VaultActionCheck} from "../mocks/VaultActionCheck.sol";

import "forge-std/Test.sol";

import {Role} from "../../../src/token/interfaces/IRoleHook.sol";
import {HookData} from "../../../src/token/interfaces/ITransferHook.sol";

contract DepositOnlyTest is Test {
    using VaultActionCheck for *;

    PoolId constant POOL = PoolId.wrap(1);
    PoolId constant OTHER_POOL = PoolId.wrap(2);
    ShareClassId constant SC = ShareClassId.wrap(bytes16("sc1"));

    MockShareToken share = new MockShareToken();
    MockRoot root = new MockRoot();
    ShareTokenHook hook;

    address spoke = makeAddr("spoke");
    address crosschainSource = makeAddr("crosschainSource");
    address escrow = makeAddr("escrow");
    address relay = makeAddr("relay");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address stranger = makeAddr("stranger");
    address ownVault = makeAddr("ownVault");
    address foreignVault = makeAddr("foreignVault");

    function setUp() public {
        MockEscrowProvider provider = new MockEscrowProvider();
        provider.setEscrow(POOL, escrow);
        MockVaultRegistry registry = new MockVaultRegistry();
        registry.setShareToken(POOL, SC, address(share));
        registry.setShareToken(OTHER_POOL, SC, makeAddr("otherShare"));
        registry.setVault(ownVault, POOL, SC, true);
        registry.setVault(foreignVault, OTHER_POOL, SC, true);
        root.setEndorsed(relay, true);
        root.setEndorsed(spoke, true);
        root.setEndorsed(crosschainSource, true);

        hook = new ShareTokenHook(
            address(root),
            makeAddr("envoy"),
            address(registry),
            spoke,
            crosschainSource,
            address(this),
            address(provider),
            HookPolicies.depositOnly()
        );

        // Alice and Bob are members; a stranger is not
        share.setHookData(alice, _member());
        share.setHookData(bob, _member());
    }

    function _member() internal view returns (bytes16) {
        return bytes16(uint128(uint64(block.timestamp + 365 days)) << 64);
    }

    function _leg(address from, address to) internal returns (bool) {
        HookData memory d = HookData(share.hookDataOf(from), share.hookDataOf(to));
        vm.prank(address(share));
        return hook.checkERC20Transfer(from, to, 1, d);
    }

    function _action(VaultActionKind kind, address controller, address owner, address receiver)
        internal
        view
        returns (bool)
    {
        return hook.checkAction(address(share), VaultAction(kind, controller, owner, receiver, 1));
    }

    //----------------------------------------------------------------------------------------------
    // Deposits
    //----------------------------------------------------------------------------------------------

    function testAMemberDepositsEndToEnd() public {
        assertTrue(_action(VaultActionKind.DepositRequest, alice, alice, alice), "request");
        assertTrue(_leg(address(0), escrow), "the issuance into the escrow that fills it");
        assertTrue(_action(VaultActionKind.DepositClaim, alice, alice, alice), "claim");
        assertTrue(_leg(escrow, alice), "the delivery out of the escrow");
        assertTrue(_action(VaultActionKind.InstantDeposit, alice, alice, alice), "instant deposit");
        assertTrue(_leg(address(0), alice), "its issuance");
    }

    function testANonMemberCannotDeposit() public {
        assertFalse(_action(VaultActionKind.DepositRequest, stranger, stranger, stranger), "request");
        assertFalse(_action(VaultActionKind.InstantDeposit, stranger, stranger, stranger), "instant deposit");
        assertFalse(_leg(address(0), stranger), "issuance");
        assertFalse(_leg(escrow, stranger), "delivery");
    }

    function testADepositMadeForAnotherMemberIsStillADeposit() public view {
        assertTrue(_action(VaultActionKind.DepositRequest, bob, alice, bob), "a request for another controller");
        assertTrue(_action(VaultActionKind.InstantDeposit, alice, alice, bob), "an instant deposit to another");
    }

    function testACancelledDepositIsRefundedToAnyUnfrozenAccount() public {
        assertTrue(_action(VaultActionKind.DepositRefundClaim, stranger, address(0), stranger));
        assertTrue(_action(VaultActionKind.RedeemRefundClaim, stranger, address(0), stranger));

        share.setHookData(stranger, bytes16(uint128(1)));
        assertFalse(_action(VaultActionKind.DepositRefundClaim, stranger, address(0), stranger), "a freeze refuses it");
    }

    //----------------------------------------------------------------------------------------------
    // Nothing leaves
    //----------------------------------------------------------------------------------------------

    function testNoTransferPassesWhitelistedOrNot() public {
        assertFalse(_leg(alice, bob), "member to member");
        assertFalse(_leg(alice, stranger), "member to non-member");
        assertFalse(_leg(alice, escrow), "into the escrow");
        assertFalse(_leg(alice, relay), "to an endorsed contract");
        assertFalse(_leg(alice, spoke), "to the spoke, which is how an outbound bridge starts");
        assertFalse(_leg(address(0), crosschainSource), "the mint that starts an arrival");
        assertFalse(_leg(crosschainSource, alice), "the receipt of a bridged transfer");
    }

    function testNoRedemptionPassesWhitelistedOrNot() public view {
        assertFalse(_action(VaultActionKind.RedeemRequest, alice, alice, alice), "request");
        assertFalse(_action(VaultActionKind.RedeemRequest, bob, alice, bob), "request for another controller");
        assertFalse(_action(VaultActionKind.InstantRedeem, alice, alice, alice), "instant redemption");
        assertFalse(_action(VaultActionKind.RedeemRequestTransfer, alice, alice, bob), "request transfer");
    }

    function testAPositionCannotMoveBetweenParties() public view {
        assertFalse(_action(VaultActionKind.DepositRequestTransfer, alice, alice, bob), "a request handed over");
        assertFalse(_action(VaultActionKind.DepositClaim, alice, alice, bob), "a claim delivered to another");
    }

    function testAFilledRedemptionIsStillPaidToAMember() public view {
        assertTrue(_action(VaultActionKind.RedeemClaim, alice, alice, alice), "paid to its controller");
        assertFalse(_action(VaultActionKind.RedeemClaim, stranger, stranger, stranger), "not to a non-member");
    }

    /// @dev A redemption requested before the switch is still revoked: the vault hands the shares to the spoke in a
    ///      plain transfer and the spoke burns them, both decided as the fulfillment.
    function testARevocationStillReachesTheSpoke() public {
        assertEq(uint8(hook.leg(address(share), ownVault, spoke)), uint8(IShareTokenHook.Kind.Fulfill));
        assertTrue(_leg(ownVault, spoke), "the vault's hand-over to the spoke");
        assertTrue(_leg(spoke, address(0)), "the spoke's burn");

        assertFalse(_leg(foreignVault, spoke), "another share class's vault is a holder");
        assertFalse(_leg(ownVault, alice), "the vault to anyone else");
    }

    function testABurnNeedsNoMembership() public {
        assertEq(uint8(hook.leg(address(share), stranger, address(0))), uint8(IShareTokenHook.Kind.Burn));
        assertTrue(_leg(stranger, address(0)));
    }

    function testAFreezeStillBindsADeposit() public {
        share.setHookData(alice, bytes16(uint128(uint64(block.timestamp + 365 days)) << 64 | 1));

        assertFalse(_action(VaultActionKind.DepositRequest, alice, alice, alice), "a frozen controller");
        assertFalse(_leg(escrow, alice), "a frozen receiver");
    }

    function testItIsTheDepositOnlyPolicy() public view {
        assertEq(hook.policy(), HookPolicies.depositOnly());
        assertEq(uint8(hook.access(Role.Entry)), uint8(Access.Members), "entry, read per role");
        assertEq(uint8(hook.access(Role.Transfer)), uint8(Access.Nobody), "transfer, read per role");
    }
}
