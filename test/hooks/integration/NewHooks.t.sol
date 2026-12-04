// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {CastLib} from "../../../src/misc/libraries/CastLib.sol";

import {RequestId} from "../../../src/core/types/RequestId.sol";

import {UpdateRestrictionMessageLib} from "../../../src/token/hooks/libraries/UpdateRestrictionMessageLib.sol";

import {IAsyncVault} from "../../../src/vaults/interfaces/IAsyncVault.sol";

import {EndToEndFlows} from "../../integration/EndToEnd.t.sol";
import {IShareToken} from "../../../src/token/interfaces/IShareToken.sol";
import {ITransferHook} from "../../../src/token/interfaces/ITransferHook.sol";
import {IntegrationConstants} from "../../integration/utils/IntegrationConstants.sol";

/// @dev The new hooks behind a real vault: the instant lane deposits and redeems in one call each, so every role check
///      and share leg of a deposit and an exit runs through the share token's hook.
/// forge-config: default.isolate = true
abstract contract NewHooksVaultTest is EndToEndFlows {
    using CastLib for address;
    using UpdateRestrictionMessageLib for *;

    address immutable INVESTOR_B = makeAddr("INVESTOR_B");

    IAsyncVault vault;
    IShareToken share;

    function _hookUnderTest() internal view virtual returns (address);

    function setUp() public virtual override {
        super.setUp();
        _configurePool(true);
        _configurePrices(IntegrationConstants.assetPrice(), IntegrationConstants.sharePrice());
        vault = _deployInstantVault();
        lastInstantVault = address(vault);
        _configureInstantLane(USDC_AMOUNT_1 * 10, 0, 0, address(0));
        share = IShareToken(vault.share());

        vm.startPrank(FM);
        _setHook(s, _hookUnderTest());
        vm.stopPrank();

        _restrict(_updateRestrictionMemberMsg(INVESTOR_A));
        _restrict(_updateRestrictionMemberMsg(INVESTOR_B));

        s.usdc.mint(INVESTOR_A, USDC_AMOUNT_1 * 10);
        vm.prank(INVESTOR_A);
        s.usdc.approve(address(vault), type(uint256).max);
    }

    function _restrict(bytes memory update) internal {
        vm.prank(FM);
        h.hub.updateRestriction{value: GAS}(POOL_A, SC_1, s.centrifugeId, update, EXTRA_GAS, REFUND);
    }
}

contract DepositOnlyVaultTest is NewHooksVaultTest {
    function _hookUnderTest() internal view override returns (address) {
        return address(deployA.depositOnlyHook());
    }

    function testAMemberDepositsAndNothingLeaves() public {
        vm.prank(INVESTOR_A);
        uint256 shares = vault.deposit(USDC_AMOUNT_1, INVESTOR_A);
        assertEq(share.balanceOf(INVESTOR_A), shares, "issued");

        vm.startPrank(INVESTOR_A);
        vm.expectRevert(ITransferHook.TransferBlocked.selector);
        vault.redeem(shares, INVESTOR_A);

        vm.expectRevert();
        share.transfer(INVESTOR_B, shares);
        vm.stopPrank();

        assertEq(share.balanceOf(INVESTOR_A), shares, "still held");
    }

    function testADepositForAnotherMemberStillWorks() public {
        vm.prank(INVESTOR_A);
        uint256 shares = vault.deposit(USDC_AMOUNT_1, INVESTOR_B);

        assertEq(share.balanceOf(INVESTOR_B), shares);
    }

    /// @dev A redemption requested under a flavor that allowed it is still revoked and paid after the switch: the
    ///      vault hands the revoked shares to the spoke in a plain transfer, which is part of the fulfillment.
    function testARedemptionOpenBeforeTheSwitchIsStillFilled() public {
        address fullRestrictions = address(deployA.fullRestrictionsHook());
        vm.prank(FM);
        _setHook(s, fullRestrictions);

        vm.startPrank(INVESTOR_A);
        uint128 shares = uint128(vault.deposit(USDC_AMOUNT_1, INVESTOR_A));
        RequestId requestId = RequestId.wrap(vault.requestRedeem(shares, INVESTOR_A, INVESTOR_A));
        vm.stopPrank();

        address depositOnly = _hookUnderTest();
        vm.prank(FM);
        _setHook(s, depositOnly);
        _fulfill(false, requestId, shares);

        assertEq(share.totalSupply(), 0, "the revoked shares are burned");
        uint256 payout = vault.maxWithdraw(INVESTOR_A);
        assertGt(payout, 0, "the payout is claimable");

        uint256 before = s.usdc.balanceOf(INVESTOR_A);
        vm.prank(INVESTOR_A);
        vault.redeem(shares, INVESTOR_A);
        assertEq(s.usdc.balanceOf(INVESTOR_A) - before, payout, "and paid to a member");
    }

    function testANonMemberCannotDeposit() public {
        address stranger = makeAddr("stranger");
        s.usdc.mint(stranger, USDC_AMOUNT_1);

        vm.startPrank(stranger);
        s.usdc.approve(address(vault), USDC_AMOUNT_1);
        vm.expectRevert(ITransferHook.TransferBlocked.selector);
        vault.deposit(USDC_AMOUNT_1, stranger);
        vm.stopPrank();
    }
}
