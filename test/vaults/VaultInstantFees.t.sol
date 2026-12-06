// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {RecordingRoute} from "./LiquidityRouteIntegration.t.sol";
import {IsContract, MockERC20, MockShareToken} from "./Vault.t.sol";

import {D18} from "../../src/misc/types/D18.sol";
import {MathLib} from "../../src/misc/libraries/MathLib.sol";

import {PoolId} from "../../src/core/types/PoolId.sol";
import {ISpoke} from "../../src/core/spoke/interfaces/ISpoke.sol";
import {ShareClassId} from "../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../src/core/spoke/interfaces/IEscrow.sol";
import {AssetId, newAssetId} from "../../src/core/types/AssetId.sol";
import {VaultDetails, ISpokeRegistry} from "../../src/core/spoke/interfaces/ISpokeRegistry.sol";

import {Vault} from "../../src/vaults/Vault.sol";
import {IVault} from "../../src/vaults/interfaces/IVault.sol";
import {IVaultOracle} from "../../src/vaults/oracles/interfaces/IVaultOracle.sol";
import {ReserveInstantPolicy} from "../../src/vaults/policies/ReserveInstantPolicy.sol";
import {
    IAsyncVault,
    IVaultErrors,
    IVaultEvents,
    VaultConfig,
    VaultPlugins
} from "../../src/vaults/interfaces/IAsyncVault.sol";
import {
    IInstantPolicy,
    IRequestPolicy,
    ILiquidityRoute,
    IReserveInstantPolicy,
    ISettlementObserver
} from "../../src/vaults/policies/interfaces/IVaultPlugins.sol";

import "forge-std/Test.sol";

import {IShareToken} from "../../src/token/interfaces/IShareToken.sol";

/// @dev An exit fee retained in the escrow whose rate is picked on the amount quoted: 10% below 1,100, 5% from there.
///      Quoting the payout exact-out then retains more than quoting the gross exact-in.
contract TieredRetainedPolicy {
    function maxInstantRedeem(address, address) external pure returns (uint128) {
        return type(uint128).max;
    }

    function quoteInstantRedeem(address, address, address, uint128 assets, bool exactOut)
        external
        pure
        returns (int128, address)
    {
        uint256 bps = assets < 1_100e6 ? 1_000 : 500;
        uint256 base = exactOut ? MathLib.BPS - bps : MathLib.BPS;
        return (int128(uint128(MathLib.fractionOf(assets, bps, base, MathLib.Rounding.Up))), address(0));
    }

    function onInstantRedeem(address, address, address, uint128, bool) external {}
}

/// @dev A 10% exit fee retained when the owner is paid and paid out to `payee` when another receiver is.
contract ReceiverRetainedPolicy {
    address immutable payee;

    constructor(address payee_) {
        payee = payee_;
    }

    function maxInstantRedeem(address, address) external pure returns (uint128) {
        return type(uint128).max;
    }

    function quoteInstantRedeem(address, address sender, address receiver, uint128 assets, bool exactOut)
        external
        view
        returns (int128, address)
    {
        uint256 base = exactOut ? MathLib.BPS - 1_000 : MathLib.BPS;
        return (
            int128(uint128(MathLib.fractionOf(assets, 1_000, base, MathLib.Rounding.Up))),
            receiver == sender ? address(0) : payee
        );
    }

    function onInstantRedeem(address, address, address, uint128, bool) external {}
}

/// @dev The instant spread through the shipped policy: the exact-in entrypoints (`deposit`,
///      `redeem`) and the exact-out ones (`mint`, `withdraw`) charge it on the same base, the gross,
///      so routing through either costs the same.
contract VaultInstantFeesTest is Test {
    PoolId constant POOL = PoolId.wrap(1);
    ShareClassId constant SC = ShareClassId.wrap(bytes16("sc1"));
    AssetId immutable ASSET_ID = newAssetId(0, 1);
    D18 constant ONE = D18.wrap(1e18);

    address spoke = address(new IsContract());
    address escrow = address(new IsContract());
    address spokeRegistry = address(new IsContract());
    address oracle = address(new IsContract());
    address envoy = makeAddr("envoy");
    address investor = makeAddr("investor");
    address feeRecipient = makeAddr("feeRecipient");

    MockERC20 asset = new MockERC20(6);
    ReserveInstantPolicy policy;
    MockShareToken share = new MockShareToken(18);
    IAsyncVault v;

    function setUp() public {
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.spokeRegistry.selector), abi.encode(spokeRegistry));
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.escrow.selector), abi.encode(escrow));
        vm.mockCall(escrow, abi.encodeWithSelector(IEscrow.holding.selector), abi.encode(uint128(0), uint128(0)));
        policy = new ReserveInstantPolicy(ISpoke(spoke), envoy);
        v = _deploy(IInstantPolicy(address(policy)), ILiquidityRoute(address(0)));

        vm.mockCall(
            spokeRegistry,
            abi.encodeWithSelector(ISpokeRegistry.vaultDetails.selector),
            abi.encode(VaultDetails(POOL, SC, ASSET_ID, address(asset), uint256(0), true))
        );
        vm.mockCall(oracle, abi.encodeWithSelector(IVaultOracle.prices.selector), abi.encode(ONE, ONE, true));

        bytes4[5] memory voids = [
            ISpoke.noteDeposit.selector,
            ISpoke.issue.selector,
            ISpoke.revoke.selector,
            ISpoke.withdraw.selector,
            ISpoke.transferSharesFrom.selector
        ];
        for (uint256 i; i < voids.length; i++) {
            vm.mockCall(spoke, abi.encodeWithSelector(voids[i]), "");
        }
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(uint128(1_000_000e6)));
    }

    function _deploy(IInstantPolicy instantPolicy, ILiquidityRoute route) internal returns (IAsyncVault vault_) {
        vault_ = IAsyncVault(
            address(
                new Vault(
                    POOL,
                    SC,
                    address(asset),
                    ASSET_ID,
                    IShareToken(address(share)),
                    VaultConfig({
                        foldHorizon: 0,
                        spoke: ISpoke(spoke),
                        spokeRegistry: ISpokeRegistry(spokeRegistry),
                        plugins: VaultPlugins({
                            oracle: IVaultOracle(oracle),
                            instantPolicy: instantPolicy,
                            requestPolicy: IRequestPolicy(address(0)),
                            liquidityRoute: route,
                            settlementObserver: ISettlementObserver(address(0))
                        })
                    })
                )
            )
        );
        vm.mockCall(address(vault_), abi.encodeWithSelector(IVault.poolId.selector), abi.encode(POOL));
        vm.mockCall(address(vault_), abi.encodeWithSelector(IVault.scId.selector), abi.encode(SC));
    }

    /// @dev A fee with no recipient is retained in the escrow instead of paid out.
    function _configure(uint16 feeBps, bool retained) internal {
        IReserveInstantPolicy.Config memory config_ = IReserveInstantPolicy.Config({
            feeRecipient: retained ? address(0) : feeRecipient,
            depositFeeBps: feeBps,
            redeemFeeBps: feeBps,
            redeemEnabled: true,
            gatedDeposit: false,
            gatedRedeem: false,
            maxReserve: 10_000_000e6
        });
        vm.prank(envoy);
        policy.fromHub(POOL, abi.encode(IReserveInstantPolicy.ConfigKind.Terms, address(v), abi.encode(config_)));
    }

    /// @dev A 10% fee is 10% of the gross on every entrypoint, not 10% of the net on the exact-out
    ///      ones, which would make them cost f/(1+f). Paid out or retained, the investor sees the same price.
    function testExactOutPaysTheSameRateAsExactIn(bool retained) public {
        _configure(1_000, retained);
        vm.startPrank(investor);

        assertEq(v.redeem(100e18, investor), 90e6, "redeem 100 pays 90");
        assertEq(v.withdraw(90e6, investor), 100e18, "withdrawing 90 burns 100");
        assertEq(v.deposit(100e6, investor), 90e18, "depositing 100 mints 90");
        assertEq(v.mint(90e18, investor), 100e6, "minting 90 costs 100");

        vm.stopPrank();
    }

    /// @dev Every instant entrypoint reports its pricing beside the ERC-4626 event: the fee and its
    ///      recipient, or the retained fee when there is none, and no route draw where there is no route.
    ///      The exact-out ones report the same as the exact-in ones for the same gross.
    function testEveryInstantEntrypointEmitsItsFees(bool retained) public {
        _configure(1_000, retained);
        address receiver = makeAddr("receiver");
        int128 paid = retained ? int128(0) : int128(10e6);
        address recipient = retained ? address(0) : feeRecipient;
        uint128 kept = retained ? 10e6 : 0;
        vm.startPrank(investor);

        vm.expectEmit(true, true, false, true, address(v));
        emit IVaultEvents.InstantFees(investor, receiver, true, 90e18, paid, recipient, kept, 0, ONE, ONE);
        v.deposit(100e6, receiver);

        vm.expectEmit(true, true, false, true, address(v));
        emit IVaultEvents.InstantFees(investor, receiver, true, 90e18, paid, recipient, kept, 0, ONE, ONE);
        v.mint(90e18, receiver);

        vm.expectEmit(true, true, false, true, address(v));
        emit IVaultEvents.InstantFees(investor, receiver, false, 100e18, paid, recipient, kept, 0, ONE, ONE);
        v.redeem(100e18, receiver);

        vm.expectEmit(true, true, false, true, address(v));
        emit IVaultEvents.InstantFees(investor, receiver, false, 100e18, paid, recipient, kept, 0, ONE, ONE);
        v.withdraw(90e6, receiver);

        vm.stopPrank();
    }

    /// @dev The previews agree with the executes, so `withdraw(x)` and `redeem(previewWithdraw(x))`
    ///      burn the same shares, and the round trip through either side stays within rounding.
    function testPreviewsRoundTripAcrossTheBase(uint16 feeBps, bool retained, uint128 shares) public {
        feeBps = uint16(bound(feeBps, 0, 5_000));
        shares = uint128(bound(shares, 1e18, 100_000e18));
        _configure(feeBps, retained);

        uint256 payout = v.previewRedeem(shares);
        uint256 burnt = v.previewWithdraw(payout);
        assertLe(burnt, shares, "exact-out never costs more than exact-in");
        assertApproxEqAbs(burnt, shares, 6e12, "and at most a few asset units less");

        vm.prank(investor);
        assertEq(v.withdraw(payout, investor), burnt, "withdraw burns what previewWithdraw quoted");

        uint256 cost = v.previewMint(shares);
        assertGe(v.previewDeposit(cost), shares - 6e12, "depositing the mint cost mints the shares, within rounding");
        vm.prank(investor);
        assertEq(v.mint(shares, investor), cost, "mint costs what previewMint quoted");
    }

    /// @dev ERC-4626: `withdraw(maxWithdraw)` must not need more shares than the owner holds when its
    ///      balance, not the capacity, bounds the exit. The view quotes the fee exact-in on the gross
    ///      while the withdraw re-grosses the net exact-out, and the two round differently.
    function testFuzzWithdrawingMaxWithdrawStaysWithinTheBalance(
        uint16 feeBps,
        bool retained,
        uint128 held,
        uint128 pps
    ) public {
        feeBps = uint16(bound(feeBps, 0, 6_000));
        held = uint128(bound(held, 1, 1_000e18));
        pps = uint128(bound(pps, 1e15, 1e21));
        vm.mockCall(oracle, abi.encodeWithSelector(IVaultOracle.prices.selector), abi.encode(ONE, D18.wrap(pps), true));
        _configure(feeBps, retained);
        share.setBalance(investor, held);

        uint256 maxWithdraw = v.maxWithdraw(investor);
        if (maxWithdraw == 0) return;
        vm.prank(investor);
        assertLe(v.withdraw(maxWithdraw, investor), held, "withdraw(maxWithdraw) burnt more than the balance");
    }

    /// @dev The escrow's cash bounds what leaves it. A retained fee stays, so with 1000 in the escrow and 10%
    ///      retained the lane pays out the whole 1000, burning shares worth 1111.11; a fee paid out leaves with the
    ///      payout, so the same cash pays 900.
    function testTheEscrowsCashBoundsWhatLeavesIt(bool retained) public {
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(uint128(1_000e6)));
        _configure(1_000, retained);
        share.setBalance(investor, 10_000e18);
        share.setTotalSupply(10_000e18);

        uint256 maxWithdraw = v.maxWithdraw(investor);
        assertApproxEqAbs(maxWithdraw, retained ? 1_000e6 : 900e6, 1, "the cash bounds the payout plus any paid fee");

        vm.prank(investor);
        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        v.withdraw(maxWithdraw + 2, investor);

        vm.prank(investor);
        v.withdraw(maxWithdraw, investor);
    }

    /// @dev A retained fee whose exact-in quote on the gross keeps less than its exact-out quote on the payout would
    ///      pay out more than the cash, so the capacity falls back to the cash and both max views execute within it.
    function testANonLinearRetainedFeeKeepsTheMaxViewsWithinTheCash() public {
        v = _deploy(IInstantPolicy(address(new TieredRetainedPolicy())), ILiquidityRoute(address(0)));
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(uint128(1_000e6)));
        share.setBalance(investor, 10_000e18);
        share.setTotalSupply(10_000e18);
        vm.startPrank(investor);

        uint256 snapshot = vm.snapshotState();
        assertLe(v.redeem(v.maxRedeem(investor), investor), 1_000e6, "redeem(maxRedeem) pays within the cash");
        vm.revertToState(snapshot);
        uint256 maxWithdraw = v.maxWithdraw(investor);
        assertLe(maxWithdraw, 1_000e6, "maxWithdraw is within the cash");
        v.withdraw(maxWithdraw, investor);

        vm.stopPrank();
    }

    /// @dev The capacity counts the fee as retained, quoted with the owner as receiver. Paying another receiver,
    ///      the same policy pays the fee out, which the cash cannot cover and no route can supply.
    function testAFeePaidOutForAnotherReceiverRevertsBeyondTheCash() public {
        v = _deploy(IInstantPolicy(address(new ReceiverRetainedPolicy(feeRecipient))), ILiquidityRoute(address(0)));
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(uint128(1_000e6)));
        share.setBalance(investor, 10_000e18);
        share.setTotalSupply(10_000e18);
        uint256 maxRedeem = v.maxRedeem(investor);
        vm.startPrank(investor);

        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        v.redeem(maxRedeem, makeAddr("receiver"));

        assertEq(v.redeem(1_000e18, makeAddr("receiver")), 900e6, "within the cash, the fee is paid out");
        vm.stopPrank();
    }

    /// @dev A route offering close to `uint128` of cash is worth more than the whole share supply, so the capacity
    ///      quotes no fee on it, which at 60% would overflow the policy's `int128` fee.
    function testAnUnboundedRouteKeepsTheMaxViewsQuotable() public {
        RecordingRoute route = new RecordingRoute();
        route.setAvailable(type(uint128).max - 1_000_000e6 - 1);
        v = _deploy(IInstantPolicy(address(policy)), ILiquidityRoute(address(route)));
        _configure(6_000, true);
        share.setBalance(investor, 10_000e18);
        share.setTotalSupply(10_000e18);

        assertEq(v.maxRedeem(investor), 10_000e18, "the balance bounds maxRedeem");
        assertEq(v.maxWithdraw(investor), 4_000e6, "and maxWithdraw, net of the retained fee");
        vm.prank(investor);
        v.withdraw(4_000e6, investor);
    }

    /// @dev The capacity views stay exact with a spread on the gross: the full `maxMint` and
    ///      `maxWithdraw` execute.
    function testTheMaxViewsExecuteWithASpread(bool retained) public {
        _configure(1_500, retained);

        uint256 maxWithdraw = v.maxWithdraw(investor);
        vm.prank(investor);
        v.withdraw(maxWithdraw, investor);

        uint256 maxMint = v.maxMint(investor);
        vm.prank(investor);
        v.mint(maxMint, investor);
    }
}
