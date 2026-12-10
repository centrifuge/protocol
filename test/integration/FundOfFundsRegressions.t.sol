// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {FundOfFundsBasinTest} from "./FundOfFundsBasin.t.sol";

import {ERC20} from "../../src/misc/ERC20.sol";
import {d18} from "../../src/misc/types/D18.sol";
import {CastLib} from "../../src/misc/libraries/CastLib.sol";

import {PoolId} from "../../src/core/types/PoolId.sol";
import {RequestId} from "../../src/core/types/RequestId.sol";
import {ISpoke} from "../../src/core/spoke/interfaces/ISpoke.sol";
import {ShareClassId} from "../../src/core/types/ShareClassId.sol";
import {VaultUpdateKind, ManagerKind} from "../../src/core/messaging/libraries/MessageLib.sol";

import {HookPolicies} from "../../src/token/hooks/HookPolicies.sol";
import {ShareTokenHook} from "../../src/token/hooks/ShareTokenHook.sol";

import {IVaultErrors} from "../../src/vaults/interfaces/IAsyncVault.sol";
import {ISpokeOracle} from "../../src/vaults/oracles/interfaces/IVaultOracle.sol";
import {IReserveInstantPolicy} from "../../src/vaults/policies/interfaces/IVaultPlugins.sol";
import {IVaultLiquidityRoute} from "../../src/vaults/liquidity/interfaces/IVaultLiquidityRoute.sol";

import {USD_ID} from "../../src/deployment/Currencies.sol";
import {Role, RoleCheck, IRoleHook} from "../../src/token/interfaces/IRoleHook.sol";
import {HookData, ITransferHook} from "../../src/token/interfaces/ITransferHook.sol";

/// @dev Looks like a 1:1 vault on its pool's share token to every view the route reads, but `share()`
///      names whatever token it is told to, and it pays out only `deliverBps` of what it is asked for.
contract FakeUnderlying {
    ERC20 public immutable asset;
    ERC20 public immutable registryShare;
    PoolId public immutable poolId;
    ShareClassId public immutable scId;
    address public share;
    uint256 public deliverBps = 10_000;

    /// @dev Answers for the pool and share class its pool links it under, as a vault its factory built does
    constructor(ERC20 asset_, ERC20 registryShare_, PoolId poolId_, ShareClassId scId_) {
        asset = asset_;
        registryShare = registryShare_;
        poolId = poolId_;
        scId = scId_;
        share = address(registryShare_);
    }

    /// @dev The instant lane the route asks for when it is configured, claimed whatever the contract does.
    function instantPolicy() external pure returns (address) {
        return address(1);
    }

    function setShare(address share_) external {
        share = share_;
    }

    function setDeliverBps(uint256 bps) external {
        deliverBps = bps;
    }

    /// @dev Capped at the owner's own shares, as an instant exit is, so the route holds no claim on it.
    function maxWithdraw(address owner) external view returns (uint256) {
        return registryShare.balanceOf(owner) / 1e12;
    }

    function withdrawCapacity(address) external pure returns (uint256) {
        return type(uint128).max;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares / 1e12;
    }

    function previewWithdraw(uint256 assets) external pure returns (uint256) {
        return assets * 1e12;
    }

    function withdraw(uint256 assets, address receiver) external returns (uint256 shares) {
        shares = assets * 1e12;
        registryShare.transferFrom(msg.sender, address(this), shares);
        asset.transfer(receiver, assets * deliverBps / 10_000);
    }
}

/// @dev A share token hook that lets every transfer and role check through, and on the transfer that releases the
///      routing pool's position to the route, records what a sync from there would commit: the pool's escrow holdings
///      at par, in asset units.
contract ProbeHook {
    ISpoke public immutable spoke;
    PoolId public immutable poolId;
    ShareClassId public immutable scId;
    address public immutable escrow;
    address public immutable route;
    address[] internal _assets;
    uint256[] public valueAtRelease;

    constructor(
        ISpoke spoke_,
        PoolId poolId_,
        ShareClassId scId_,
        address escrow_,
        address route_,
        address[] memory assets_
    ) {
        spoke = spoke_;
        poolId = poolId_;
        scId = scId_;
        escrow = escrow_;
        route = route_;
        _assets = assets_;
    }

    function onERC20Transfer(address from, address to, uint256, HookData calldata) external returns (bytes4) {
        if (from == escrow && to == route) {
            uint256 value = spoke.availableBalanceOf(poolId, scId, _assets[0], 0);
            for (uint256 i = 1; i < _assets.length; i++) {
                value += spoke.availableBalanceOf(poolId, scId, _assets[i], 0) / 1e12;
            }
            valueAtRelease.push(value);
        }
        return ITransferHook.onERC20Transfer.selector;
    }

    function onERC20AuthTransfer(address, address, address, uint256, HookData calldata) external pure returns (bytes4) {
        return ITransferHook.onERC20AuthTransfer.selector;
    }

    function checkERC20Transfer(address, address, uint256, HookData calldata) external pure returns (bool) {
        return true;
    }

    function onRoles(address, RoleCheck[] calldata) external pure returns (bytes4) {
        return IRoleHook.onRoles.selector;
    }

    function checkRoles(address, RoleCheck[] calldata) external pure returns (bool) {
        return true;
    }

    function maxAllowed(address, RoleCheck[] calldata) external pure returns (uint256, uint256) {
        return (type(uint256).max, type(uint256).max);
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }

    function releases() external view returns (uint256) {
        return valueAtRelease.length;
    }
}

/// @dev A vault factory that "deploys" a contract chosen in advance. Linking through it is permitted
///      to any pool for its own share classes, behind that pool's own policy.
contract FakeVaultFactory {
    address public immutable vault;

    constructor(address vault_) {
        vault = vault_;
    }

    function newVault(PoolId, ShareClassId, address, uint256, address, bytes calldata) external view returns (address) {
        return vault;
    }
}

/// @dev Bounds a payout from both sides: the ceiling through `maxAllowed`, the floor in `checkRole`.
contract PayoutBandHook is ShareTokenHook {
    uint128 public immutable minPayout;
    uint128 public immutable maxPayout;

    constructor(ShareTokenHook base, uint128 minPayout_, uint128 maxPayout_)
        ShareTokenHook(
            address(base.root()),
            base.envoy(),
            address(base.spokeRegistry()),
            address(base.spoke()),
            base.crosschainSource(),
            msg.sender,
            address(base.escrowProvider()),
            HookPolicies.freezeOnly()
        )
    {
        minPayout = minPayout_;
        maxPayout = maxPayout_;
    }

    function checkRole(address token, RoleCheck calldata check) public view override returns (bool) {
        return super.checkRole(token, check)
            && (check.role != Role.Payout || (check.assets >= minPayout && check.assets <= maxPayout));
    }

    function maxAllowed(address, RoleCheck[] calldata checks)
        external
        view
        override
        returns (uint256 maxAssets, uint256 maxShares)
    {
        maxAssets = type(uint256).max;
        maxShares = type(uint256).max;
        for (uint256 i; i < checks.length; i++) {
            if (checks[i].role == Role.Payout) maxAssets = maxPayout;
        }
    }
}

/// @dev The security review's fund-of-funds findings, replayed as their PoCs on the real two-pool chain
///      and asserting the fixed behaviour: C-4 (custody), M-1 (pool isolation) and M-2 (boundary).
/// forge-config: default.isolate = true
contract FundOfFundsRegressionTest is FundOfFundsBasinTest {
    using CastLib for *;

    address immutable CLEAN = makeAddr("CLEAN");

    function _memberOfJtrsy(address who) internal {
        vm.prank(FM);
        h.hub.updateRestriction{value: GAS}(
            POOL_A, SC_1, s.centrifugeId, _updateRestrictionMemberMsg(who), EXTRA_GAS, REFUND
        );
    }

    /// @dev The route, not the top pool's escrow, takes the underlying position and is paid by the underlying vault,
    ///      so the escrow's exemption does not cover it. Under every preset that asks membership the underlying pool
    ///      has to make the route a member: until it does, the route reads no capacity and the top vault quietly
    ///      falls back to its own cash. Under `FreezeOnly`, which the rest of this chain runs on, no step is needed.
    function testTheUnderlyingPoolMustMakeTheRouteAMemberUnderARestrictivePreset() public {
        _setUpChain();
        assertEq(vaultRoute.available(address(topVault)), LINE, "FreezeOnly needs no membership");

        vm.startPrank(FM);
        _setHook(s, address(deployA.fullRestrictionsHook()));
        vm.stopPrank();
        assertEq(vaultRoute.available(address(topVault)), 0, "a route that is no member reads no capacity");
        assertEq(topVault.maxWithdraw(INVESTOR_A), 0, "so the top vault offers none of the underlying's liquidity");

        _memberOfJtrsy(address(vaultRoute));
        assertEq(vaultRoute.available(address(topVault)), LINE, "a member route reads the line again");
        assertEq(topVault.maxWithdraw(INVESTOR_A), LINE);
    }

    /// @dev A sponsor of jTRSY's pool can credit the route a deposit request, and the pool can cancel it. The refund
    ///      puts the route in claim mode with no claimable shares, which `previewRedeem` refuses, so the route used to
    ///      read no capacity there and no draw reached the `withdraw` that pays the refund out. The refund is now what
    ///      the route offers until a draw spends it, as a redemption claim is, and the lane then reopens.
    function testARefundCreditedToTheRouteIsSpentByTheNextDraw() public {
        _setUpChain();
        uint256 before = vaultRoute.available(address(topVault));
        assertGt(before, 0, "the route offers jTRSY's liquidity");

        address sponsor = makeAddr("sponsor");
        _managerCall(
            POOL_A,
            address(s.reserveInstantPolicy),
            abi.encode(IReserveInstantPolicy.ConfigKind.Sponsor, address(jtrsyVault), abi.encode(sponsor, true))
        );
        uint128 refund = 10e6;
        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(sponsor, refund);
        vm.startPrank(sponsor);
        s.usdc.approve(address(jtrsyVault), refund);
        RequestId requestId = RequestId.wrap(jtrsyVault.requestDeposit(refund, address(vaultRoute), sponsor));
        vm.stopPrank();
        _cancel(true, requestId, refund);
        assertEq(jtrsyVault.maxWithdraw(address(vaultRoute)), refund, "the route holds the refund");

        assertEq(vaultRoute.available(address(topVault)), refund, "the refund is what the route offers");

        uint256 paid = s.usdc.balanceOf(INVESTOR_A);
        vm.prank(INVESTOR_A);
        topVault.withdraw(refund, INVESTOR_A);
        assertEq(s.usdc.balanceOf(INVESTOR_A) - paid, refund, "the exit was paid from the refund");
        assertEq(jtrsyVault.maxWithdraw(address(vaultRoute)), 0, "which is spent");
        assertEq(vaultRoute.available(address(topVault)), before, "and the instant lane reopens");
    }

    /// @dev With a refund beside a filled redemption, `previewRedeem` values the position against the filled part
    ///      alone; the draw takes the claim and burns none of the position, so the claim counts up to the position at
    ///      its price, and a pool holding less than the claim draws only its position's worth.
    function testAMixedClaimOnTheRouteCountsUpToThePosition() public {
        _setUpChain();
        address topEscrow = topVault.escrow();
        _managerCall(
            POOL_A,
            address(s.reserveInstantPolicy),
            abi.encode(IReserveInstantPolicy.ConfigKind.Sponsor, address(jtrsyVault), abi.encode(BSM, true))
        );

        // The top pool's manager takes a tenth of its jTRSY to credit the route a redemption with.
        uint128 position = uint128(jtrsy.balanceOf(topEscrow));
        uint128 kept = position - position / 10;
        vm.prank(BSM);
        s.spoke.withdraw(topPool, topSc, address(jtrsy), 0, BSM, position / 10);

        uint128 refund = 10e6;
        uint128 filled = 100e6;
        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(BSM, refund + filled);
        vm.startPrank(BSM);
        s.usdc.approve(address(jtrsyVault), refund);
        RequestId depositId = RequestId.wrap(jtrsyVault.requestDeposit(refund, address(vaultRoute), BSM));
        RequestId redeemId = RequestId.wrap(jtrsyVault.requestRedeem(position / 10, address(vaultRoute), BSM));
        s.usdc.approve(address(s.spoke), filled);
        s.spoke.deposit(POOL_A, SC_1, address(s.usdc), 0, filled);
        vm.stopPrank();
        _cancel(true, depositId, refund);
        _fulfill(false, redeemId, position / 10);

        assertEq(jtrsyVault.maxWithdraw(address(vaultRoute)), refund + filled, "the route holds the mixed claim");
        assertEq(vaultRoute.available(address(topVault)), refund + filled, "which is what the route offers");

        // Down to a sliver worth 50, the pool draws on the claim only that far.
        uint128 sliver = 50e18;
        vm.prank(BSM);
        s.spoke.withdraw(topPool, topSc, address(jtrsy), 0, BSM, kept - sliver);
        assertEq(vaultRoute.available(address(topVault)), 50e6, "the claim counts up to the position's worth");

        uint256 paid = s.usdc.balanceOf(INVESTOR_A);
        vm.prank(INVESTOR_A);
        topVault.withdraw(50e6, INVESTOR_A);
        assertEq(s.usdc.balanceOf(INVESTOR_A) - paid, 50e6, "the exit was paid from the claim");
        assertEq(jtrsy.balanceOf(topEscrow), sliver, "and the position never left the escrow");
        assertEq(jtrsyVault.maxWithdraw(address(vaultRoute)), refund + filled - 50e6, "the rest stays on the route");
    }

    //----------------------------------------------------------------------------------------------
    // C-4: an escrow counts as a member on a vault action
    //----------------------------------------------------------------------------------------------

    /// @dev sec-custody `ShareCustodyFoFPoC`: a redemption of jTRSY paid into the top pool's escrow
    ///      failed the vault-action membership check, so a fund of funds had to be whitelisted on every
    ///      underlying it held. Under FreelyTransferable, which holds the claim's receiver to
    ///      membership, the top escrow now receives the claim while a non-member still cannot.
    function testAnUnderlyingRedemptionCanBeClaimedIntoAnEscrow() public {
        _setUpChain();
        vm.startPrank(FM);
        _setHook(s, address(deployA.freelyTransferableHook()));
        vm.stopPrank();
        _memberOfJtrsy(INVESTOR_A);
        address topEscrow = topVault.escrow();

        uint128 amount = 100e6;
        vm.startPrank(INVESTOR_A);
        s.usdc.approve(address(jtrsyVault), amount);
        uint256 shares = jtrsyVault.deposit(amount, INVESTOR_A);
        RequestId requestId = RequestId.wrap(jtrsyVault.requestRedeem(shares, INVESTOR_A, INVESTOR_A));
        vm.stopPrank();

        // jTRSY's escrow is fully deployed; its manager brings back the cash the fill pays out.
        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(BSM, amount);
        vm.startPrank(BSM);
        s.usdc.approve(address(s.spoke), amount);
        s.spoke.deposit(POOL_A, SC_1, address(s.usdc), 0, amount);
        vm.stopPrank();
        _fulfill(false, requestId, uint128(shares));
        uint256 claimable = jtrsyVault.maxWithdraw(INVESTOR_A);
        assertEq(claimable, amount, "the redemption settled");

        vm.prank(INVESTOR_A);
        vm.expectRevert(ITransferHook.TransferBlocked.selector);
        jtrsyVault.withdraw(claimable, CLEAN, INVESTOR_A);

        uint256 before = s.usdc.balanceOf(topEscrow);
        vm.prank(INVESTOR_A);
        jtrsyVault.withdraw(claimable, topEscrow, INVESTOR_A);
        assertEq(s.usdc.balanceOf(topEscrow) - before, claimable, "paid into the top pool's escrow");
    }

    //----------------------------------------------------------------------------------------------
    // M-1: the route releases the registry's token, and refuses an underlying that underpays
    //----------------------------------------------------------------------------------------------

    /// @dev Links a contract of jTRSY's pool's choosing as a jTRSY vault, through its own factory, and
    ///      routes the top vault through it: every step the top pool reviews checks out.
    function _routeThroughAFake() internal returns (FakeUnderlying fake, ERC20 other) {
        fake = new FakeUnderlying(s.usdc, ERC20(address(jtrsy)), POOL_A, SC_1);
        s.usdc.mint(address(fake), VENUE);
        FakeVaultFactory factory = new FakeVaultFactory(address(fake));

        vm.startPrank(FM);
        h.hub.updateVault{value: GAS}(
            POOL_A,
            SC_1,
            s.usdcId,
            address(factory).toBytes32(),
            VaultUpdateKind.DeployAndLink,
            bytes(""),
            EXTRA_GAS,
            REFUND
        );
        vm.stopPrank();
        assertTrue(s.spokeRegistry.isLinked(address(fake)), "the fake is a linked vault of jTRSY's pool");

        address[] memory routes = new address[](1);
        routes[0] = address(fake);
        _managerCall(
            POOL_A,
            address(vaultRoute),
            abi.encode(IVaultLiquidityRoute.ConfigKind.Consent, address(fake), abi.encode(address(topVault), true))
        );
        _managerCall(
            topPool,
            address(vaultRoute),
            abi.encode(IVaultLiquidityRoute.ConfigKind.Routes, address(topVault), abi.encode(routes))
        );

        // A second asset the top pool holds under the same share class.
        other = new ERC20(18);
        other.mint(BSM, 1_000e18);
        vm.startPrank(ANY);
        s.spoke.registerAsset{value: GAS}(h.centrifugeId, address(other), 0, ANY);
        vm.stopPrank();
        vm.startPrank(BSM);
        other.approve(address(s.spoke), 1_000e18);
        s.spoke.deposit(topPool, topSc, address(other), 0, 1_000e18);
        vm.stopPrank();
    }

    /// @dev sec-pool-isolation M-1: the route asked the underlying which token to release, so an
    ///      underlying naming another of the top pool's assets drew that asset out of its escrow. The
    ///      token now comes from the registry: only the top pool's jTRSY position moves.
    function testTheRouteReleasesTheRegistrysTokenNotTheUnderlyings() public {
        _setUpChain();
        (FakeUnderlying fake, ERC20 other) = _routeThroughAFake();
        fake.setShare(address(other));
        address topEscrow = topVault.escrow();
        uint256 jtrsyBefore = jtrsy.balanceOf(topEscrow);

        vm.prank(INVESTOR_A);
        topVault.withdraw(250e6, INVESTOR_A);

        assertEq(other.balanceOf(topEscrow), 1_000e18, "the asset the underlying named never left");
        assertEq(other.balanceOf(address(fake)), 0);
        assertEq(jtrsy.balanceOf(topEscrow), jtrsyBefore - 250e18, "the jTRSY position paid for the draw");
        assertEq(jtrsy.balanceOf(address(fake)), 250e18);
        assertEq(s.usdc.balanceOf(INVESTOR_A), USDC_AMOUNT_1 - DEPOSIT + 250e6, "and the investor was paid");
    }

    /// @dev M-1's second half: nothing checked the underlying delivered, so the shortfall was noted as
    ///      deposited and paid out of whatever else the escrow held. A short delivery now reverts the
    ///      exit, and the position stays where it was.
    function testAnUnderlyingThatUnderdeliversIsRefused() public {
        _setUpChain();
        (FakeUnderlying fake,) = _routeThroughAFake();
        fake.setDeliverBps(5_000);
        uint256 jtrsyBefore = jtrsy.balanceOf(topVault.escrow());

        vm.prank(INVESTOR_A);
        vm.expectRevert(IVaultLiquidityRoute.InsufficientLiquidity.selector);
        topVault.withdraw(250e6, INVESTOR_A);

        assertEq(jtrsy.balanceOf(topVault.escrow()), jtrsyBefore, "the position stayed");
        assertEq(fof.balanceOf(INVESTOR_A), DEPOSIT * 1e12, "and so did the investor's shares");
    }

    //----------------------------------------------------------------------------------------------
    // M-2: an underlying pool's invalid prices do not take down the top vault's own lane
    //----------------------------------------------------------------------------------------------

    uint128 constant OWN_LIQUIDITY = 500e6;

    function _fundTopEscrow() internal {
        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(BSM, OWN_LIQUIDITY);
        vm.startPrank(BSM);
        s.usdc.approve(address(s.spoke), OWN_LIQUIDITY);
        s.spoke.deposit(topPool, topSc, address(s.usdc), 0, OWN_LIQUIDITY);
        vm.stopPrank();
    }

    /// @dev Exits the top escrow can pay alone go through, on both entrypoints, and both views report
    ///      that escrow rather than reverting.
    function _assertOwnLiquidityStillExits() internal {
        assertEq(vaultRoute.available(address(topVault)), 0, "the route quotes nothing");
        assertEq(topVault.maxWithdraw(INVESTOR_A), OWN_LIQUIDITY, "maxWithdraw is the top escrow's");
        assertEq(topVault.maxRedeem(INVESTOR_A), uint256(OWN_LIQUIDITY) * 1e12, "and so is maxRedeem");

        uint256 before = s.usdc.balanceOf(INVESTOR_A);
        vm.startPrank(INVESTOR_A);
        topVault.withdraw(100e6, INVESTOR_A);
        topVault.redeem(100e18, INVESTOR_A);
        vm.stopPrank();
        assertEq(s.usdc.balanceOf(INVESTOR_A) - before, 200e6, "paid from the top escrow");
        assertEq(s.usdc.balanceOf(address(basin)), VENUE, "without touching the venue");
    }

    /// @dev sec-boundary `SecBoundaryRoutePoC`, pause: jTRSY's pool pausing its own oracle reverted
    ///      every jTRSY quote, which took down the top vault's views and every instant exit.
    function testAnUnderlyingPoolPausingItsOracleLeavesTheTopVaultsLane() public {
        _setUpChain();
        _fundTopEscrow();

        _managerCall(POOL_A, address(s.spokeOracle), abi.encode(ISpokeOracle.ConfigKind.SetPaused, true));
        vm.expectRevert(IVaultErrors.InvalidPrice.selector);
        jtrsyVault.previewRedeem(1e18);

        _assertOwnLiquidityStillExits();
    }

    /// @dev Same, with no deliberate action: jTRSY's prices simply go stale while the top pool keeps
    ///      its own fresh.
    function testAnUnderlyingPoolsStalePricesLeaveTheTopVaultsLane() public {
        _setUpChain();
        _fundTopEscrow();

        vm.warp(block.timestamp + 2 days);
        vm.startPrank(FM);
        h.hub.updateSharePrice(topPool, topSc, d18(1, 1), uint64(block.timestamp));
        h.hub.notifySharePrice{value: GAS}(topPool, topSc, s.centrifugeId, REFUND);
        h.hub.notifyAssetPrice{value: GAS}(topPool, topSc, s.usdcId, REFUND);
        vm.stopPrank();

        (,, bool topValid) = s.spokeOracle.prices(topPool, topSc, s.usdcId);
        (,, bool jtrsyValid) = s.spokeOracle.prices(POOL_A, SC_1, s.usdcId);
        assertTrue(topValid, "the top pool's prices are fresh");
        assertFalse(jtrsyValid, "jTRSY's are stale");

        _assertOwnLiquidityStillExits();
    }

    //----------------------------------------------------------------------------------------------
    // A draw keeps the routing pool's value at every call out
    //----------------------------------------------------------------------------------------------

    /// @dev A third pool, `C`, with a share class the top pool can hold, and a fake vault of its own linked on it.
    function _createPoolC() internal returns (PoolId poolC, ShareClassId scC, ERC20 cToken, FakeUnderlying fake) {
        poolC = h.hubRegistry.poolId(CENTRIFUGE_ID_A, 3);
        scC = h.shareClassManager.previewNextShareClassId(poolC);

        vm.startPrank(address(h.protocolGuardian.safe()));
        h.opsGuardian.createPool(poolC, FM, USD_ID);
        vm.stopPrank();

        vm.startPrank(FM);
        h.hub.addShareClass(poolC, "C", "C", bytes32(bytes8(poolC.raw())));
        h.hub.notifyPool{value: GAS}(poolC, s.centrifugeId, REFUND);
        h.hub.notifyShareClass{value: GAS}(
            poolC, scC, s.centrifugeId, address(s.shareTokenRegistrar).toBytes32(), "", 0, REFUND
        );
        h.hub.updateManager{value: GAS}(poolC, s.centrifugeId, ManagerKind.Spoke, BSM.toBytes32(), true, REFUND);
        vm.stopPrank();
        cToken = ERC20(address(s.spokeRegistry.shareToken(poolC, scC)));

        fake = new FakeUnderlying(s.usdc, cToken, poolC, scC);
        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(address(fake), VENUE);
        FakeVaultFactory factory = new FakeVaultFactory(address(fake));
        vm.startPrank(FM);
        h.hub.updateVault{value: GAS}(
            poolC,
            scC,
            s.usdcId,
            address(factory).toBytes32(),
            VaultUpdateKind.DeployAndLink,
            bytes(""),
            EXTRA_GAS,
            REFUND
        );
        vm.stopPrank();
        _managerCall(
            poolC,
            address(vaultRoute),
            abi.encode(IVaultLiquidityRoute.ConfigKind.Consent, address(fake), abi.encode(address(topVault), true))
        );

        vm.startPrank(ANY);
        s.spoke.registerAsset{value: GAS}(h.centrifugeId, address(cToken), 0, ANY);
        vm.stopPrank();
    }

    /// @dev Routes `[jTRSY, C]`, 10 in jTRSY and 990 in C, and a 500 exit. Releasing jTRSY's shares calls the hook
    ///      jTRSY's pool chose, while C's position is still held: had the whole draw been booked as cash before the
    ///      release, a sync from that hook would commit 1,490 against 1,000 shares. Each leg's cash is booked right
    ///      before its release, so the hook sees the 1,000 the pool started with.
    function testAReleasesHookSeesThePoolAtItsStartingValue() public {
        _setUpChain();
        (PoolId poolC, ShareClassId scC, ERC20 cToken, FakeUnderlying fake) = _createPoolC();
        address topEscrow = topVault.escrow();

        vm.startPrank(BSM);
        s.spoke.withdraw(topPool, topSc, address(jtrsy), 0, BSM, 990e18);
        s.spoke.issue(poolC, scC, BSM, 990e18);
        cToken.approve(address(s.spoke), 990e18);
        s.spoke.deposit(topPool, topSc, address(cToken), 0, 990e18);
        vm.stopPrank();

        address[] memory routes = new address[](2);
        routes[0] = address(jtrsyVault);
        routes[1] = address(fake);
        _managerCall(
            topPool,
            address(vaultRoute),
            abi.encode(IVaultLiquidityRoute.ConfigKind.Routes, address(topVault), abi.encode(routes))
        );

        address[] memory held = new address[](3);
        held[0] = address(s.usdc);
        held[1] = address(jtrsy);
        held[2] = address(cToken);
        ProbeHook probe = new ProbeHook(s.spoke, topPool, topSc, topEscrow, address(vaultRoute), held);
        vm.startPrank(FM);
        _setHook(s, address(probe));
        vm.stopPrank();

        vm.prank(INVESTOR_A);
        topVault.withdraw(500e6, INVESTOR_A);

        assertEq(probe.releases(), 1, "the hook ran on jTRSY's release");
        assertEq(probe.valueAtRelease(0), DEPOSIT, "and saw the pool at the value it started with");
        assertEq(cToken.balanceOf(topEscrow), 500e18, "C paid the rest");
        assertEq(jtrsy.balanceOf(topEscrow), 0, "after jTRSY's 10");
    }

    /// @dev A reservation beyond the escrow's total meets whatever the route draws in first, so a draw would have to
    ///      raise it as well and a one-share exit would sell that much of jTRSY. The route adds nothing until the
    ///      reservations are covered.
    function testAnOverReservedEscrowClosesTheRouteUntilCovered(uint128 ahead) public {
        _setUpChain();
        ahead = uint128(bound(ahead, 1, LINE));
        assertEq(topVault.maxWithdraw(INVESTOR_A), LINE, "the route backs the lane");

        vm.prank(BSM);
        s.spoke.reserve(topPool, topSc, address(s.usdc), 0, ahead, BSM, bytes32("ahead"));

        assertEq(topVault.withdrawCapacity(INVESTOR_A), 0, "the route adds nothing while over-reserved");
        assertEq(topVault.maxRedeem(INVESTOR_A), 0, "and the lane reports none");
        vm.prank(INVESTOR_A);
        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        topVault.redeem(1e18, INVESTOR_A);

        vm.prank(BSM);
        s.spoke.unreserve(topPool, topSc, address(s.usdc), 0, ahead, BSM, bytes32("ahead"));
        assertEq(topVault.maxWithdraw(INVESTOR_A), LINE, "covering the reservation reopens the route");
        vm.prank(INVESTOR_A);
        topVault.redeem(1e18, INVESTOR_A);
        assertEq(s.usdc.balanceOf(address(basin)), VENUE - 1e6, "an exit draws only its own shortfall");
    }

    /// @dev An instant deposit raises the escrow's total without a reservation, so its cash covers the over-reservation
    ///      and the exit of its shares is drawn from jTRSY instead.
    function testADepositCoveringTheOverReservationLetsTheNextExitSellThePosition() public {
        _setUpChain();
        uint128 over = 300e6;
        address trader = makeAddr("trader");

        vm.prank(BSM);
        s.spoke.reserve(topPool, topSc, address(s.usdc), 0, over, BSM, bytes32("ahead"));
        assertEq(topVault.maxWithdraw(INVESTOR_A), 0, "over-reserved, the route adds nothing");

        vm.prank(ERC20_DEPLOYER);
        s.usdc.mint(trader, over);
        vm.startPrank(trader);
        s.usdc.approve(address(topVault), over);
        uint256 shares = topVault.deposit(over, trader);
        vm.stopPrank();
        assertGt(topVault.maxWithdraw(trader), 0, "the deposit reopened the route");

        uint256 position = jtrsy.balanceOf(topVault.escrow());
        vm.prank(trader);
        assertEq(topVault.redeem(shares, trader), over, "at no spread the round trip costs the trader nothing");
        assertEq(
            position - jtrsy.balanceOf(topVault.escrow()), uint256(over) * 1e12, "and the route sold that much jTRSY"
        );
    }

    /// @dev With an exit fee, the vault sizes shares for the payout cap without the fee's gross-up, so it asks the hook
    ///      about a payout below the band's floor.
    function testAPayoutBandWithAnExitFeeReadsAsNoRouteCapacity() public {
        _setUpChain();
        uint128 cap = 200e6;
        PayoutBandHook band = new PayoutBandHook(s.freezeOnlyHook, 199e6, cap);
        vm.startPrank(FM);
        _setHook(s, address(band));
        vm.stopPrank();

        _jtrsyExitFee(0);
        assertEq(jtrsyVault.withdrawCapacity(address(vaultRoute)), cap, "without a fee the band admits the cap");

        _jtrsyExitFee(100);
        assertEq(jtrsyVault.withdrawCapacity(address(vaultRoute)), 0, "with a fee jTRSY reads none");
        assertEq(vaultRoute.available(address(topVault)), 0, "so the route offers none");
        assertEq(topVault.maxWithdraw(INVESTOR_A), 0);
        vm.prank(INVESTOR_A);
        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        topVault.withdraw(cap, INVESTOR_A);
    }

    function _jtrsyExitFee(uint16 bps) internal {
        bytes memory terms = abi.encode(makeAddr("feeRecipient"), uint16(0), bps, true, false, false, 10 * DEPOSIT);
        _managerCall(
            POOL_A,
            address(s.reserveInstantPolicy),
            abi.encode(IReserveInstantPolicy.ConfigKind.Terms, address(jtrsyVault), terms)
        );
    }
}
