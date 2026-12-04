// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {AmpleEscrow, IsContract, MockERC20, MockShareToken} from "./Vault.t.sol";

import {d18} from "../../src/misc/types/D18.sol";
import {MathLib} from "../../src/misc/libraries/MathLib.sol";

import {PoolId} from "../../src/core/types/PoolId.sol";
import {ISpoke} from "../../src/core/spoke/interfaces/ISpoke.sol";
import {ShareClassId} from "../../src/core/types/ShareClassId.sol";
import {AssetId, newAssetId} from "../../src/core/types/AssetId.sol";
import {ISpokeRegistry, VaultDetails} from "../../src/core/spoke/interfaces/ISpokeRegistry.sol";

import {Vault} from "../../src/vaults/Vault.sol";
import {PerRequestPolicy} from "../../src/vaults/policies/RequestPolicies.sol";
import {IVaultOracle} from "../../src/vaults/oracles/interfaces/IVaultOracle.sol";
import {IAsyncVault, IVaultErrors, VaultConfig, VaultPlugins} from "../../src/vaults/interfaces/IAsyncVault.sol";
import {
    IInstantPolicy,
    IRequestPolicy,
    ILiquidityRoute,
    ISettlementObserver
} from "../../src/vaults/policies/interfaces/IVaultPlugins.sol";

import "forge-std/Test.sol";

import {IShareToken} from "../../src/token/interfaces/IShareToken.sol";
import {IRoleHook, Role, RoleCheck} from "../../src/token/interfaces/IRoleHook.sol";

/// @dev An instant policy charging a signed rate in basis points: positive is a fee, paid to the recipient or retained
///      with none, negative a rebate the recipient pays.
contract SignedFeePolicy {
    uint128 public dCap;
    uint128 public rCap;
    int256 public dBps;
    int256 public rBps;
    address public recipient;

    function set(uint128 d, uint128 r, int256 db, int256 rb, address rec) external {
        (dCap, rCap, dBps, rBps, recipient) = (d, r, db, rb, rec);
    }

    function maxInstantDeposit(address, address) external view returns (uint128) {
        return dCap;
    }

    function maxInstantRedeem(address, address) external view returns (uint128) {
        return rCap;
    }

    function _fee(uint128 a, bool exactOut, int256 bps) internal pure returns (int128) {
        if (bps >= 0) {
            uint256 b = uint256(bps);
            if (!exactOut) return MathLib.toInt128((MathLib.mulDiv(a, b, 10_000, MathLib.Rounding.Up)));
            uint256 g = MathLib.mulDiv(a, 10_000, 10_000 - b, MathLib.Rounding.Up);
            return MathLib.toInt128((g - a));
        }
        uint256 r = uint256(-bps);
        if (!exactOut) return -MathLib.toInt128((MathLib.mulDiv(a, r, 10_000, MathLib.Rounding.Down)));
        return -MathLib.toInt128((MathLib.mulDiv(a, r, 10_000 + r, MathLib.Rounding.Down)));
    }

    function quoteInstantDeposit(address, address, address, uint128 a, bool exactOut)
        external
        view
        returns (int128, address)
    {
        return (_fee(a, exactOut, dBps), recipient);
    }

    function quoteInstantRedeem(address, address, address, uint128 a, bool exactOut)
        external
        view
        returns (int128, address)
    {
        return (_fee(a, exactOut, rBps), recipient);
    }

    function onInstantDeposit(address, address, address, uint128, bool) external {}
    function onInstantRedeem(address, address, address, uint128, bool) external {}

    function canCredit(address, address, address) external pure returns (bool) {
        return true;
    }
}

/// @dev A share hook capping every check's assets and shares, which it reports in `maxAllowed` and enforces in
///      `onRoles`, and refusing an exit of fewer shares, or an entry of fewer assets, than a minimum, which
///      `maxAllowed` cannot express.
contract CappingHook {
    uint256 public maxA = type(uint256).max;
    uint256 public maxS = type(uint256).max;
    uint256 public minExit;
    uint256 public minEntry;

    function set(uint256 a, uint256 s) external {
        (maxA, maxS) = (a, s);
    }

    function setMinExit(uint256 m) external {
        minExit = m;
    }

    function setMinEntry(uint256 m) external {
        minEntry = m;
    }

    function _ok(RoleCheck[] calldata checks) internal view returns (bool) {
        for (uint256 i; i < checks.length; i++) {
            if (checks[i].assets > maxA || checks[i].shares > maxS) return false;
            if (checks[i].role == Role.Exit && checks[i].shares < minExit) return false;
            if (checks[i].role == Role.Entry && checks[i].assets < minEntry) return false;
        }
        return true;
    }

    function onRoles(address, RoleCheck[] calldata checks) external view returns (bytes4) {
        require(_ok(checks), "hook cap");
        return IRoleHook.onRoles.selector;
    }

    function checkRoles(address, RoleCheck[] calldata checks) external view returns (bool) {
        return _ok(checks);
    }

    function maxAllowed(address, RoleCheck[] calldata) external view returns (uint256, uint256) {
        return (maxA, maxS);
    }
}

/// @dev ERC-4626's "a call at `max*` succeeds", with the previews on the right side of the result, across what the
///      instant lane combines: the fee's sign (charge, retained, rebate), a hook capping assets, shares or both, four
///      decimal pairs, prices, policy capacity and balances. Each lane is called at exactly its reported maximum.
contract VaultInstantMaxTest is Test {
    PoolId constant POOL = PoolId.wrap(1);
    ShareClassId constant SC = ShareClassId.wrap(bytes16("sc1"));
    AssetId immutable ASSET_ID = newAssetId(0, 1);

    address spoke = address(new IsContract());
    address spokeRegistry = address(new IsContract());
    address router = address(new IsContract());
    address oracle = address(new IsContract());
    address escrow = address(new AmpleEscrow());
    SignedFeePolicy policy = new SignedFeePolicy();
    CappingHook hook = new CappingHook();
    MockShareToken share;
    IAsyncVault v;
    address user = makeAddr("user");

    struct P {
        uint256 decSeed;
        uint128 ppa;
        uint128 pps;
        uint128 cap;
        int16 bps;
        bool retained;
        uint128 hookA;
        uint128 hookS;
        uint128 bal;
        uint8 hookMode;
    }

    function _setup(P memory p) internal {
        uint256 w = p.decSeed % 4;
        (uint8 a, uint8 s) = w == 0 ? (6, 18) : w == 1 ? (18, 6) : w == 2 ? (18, 18) : (8, 8);
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.escrow.selector), abi.encode(escrow));
        MockERC20 asset = new MockERC20(a);
        share = new MockShareToken(s);
        share.setHook(address(hook));
        v = IAsyncVault(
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
                            instantPolicy: IInstantPolicy(address(policy)),
                            requestPolicy: IRequestPolicy(address(new PerRequestPolicy(true))),
                            liquidityRoute: ILiquidityRoute(address(0)),
                            settlementObserver: ISettlementObserver(address(0))
                        })
                    })
                )
            )
        );
        vm.mockCall(
            spokeRegistry,
            abi.encodeWithSelector(ISpokeRegistry.vaultDetails.selector),
            abi.encode(VaultDetails(POOL, SC, ASSET_ID, address(asset), uint256(0), true))
        );
        _voids();
        _configure(p, a, s);
    }

    function _voids() internal {
        bytes4[9] memory voids = [
            ISpoke.noteDeposit.selector,
            ISpoke.reserve.selector,
            ISpoke.unreserve.selector,
            ISpoke.issue.selector,
            ISpoke.revoke.selector,
            ISpoke.withdraw.selector,
            ISpoke.withdrawReserved.selector,
            ISpoke.withdrawShares.selector,
            ISpoke.transferSharesFrom.selector
        ];
        for (uint256 i; i < voids.length; i++) {
            vm.mockCall(spoke, abi.encodeWithSelector(voids[i]), "");
        }
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(type(uint128).max));
    }

    function _configure(P memory p, uint8 a, uint8 s) internal {
        uint128 ppa = uint128(bound(p.ppa, 1e15, 1e21));
        uint128 pps = uint128(bound(p.pps, 1e15, 1e21));
        vm.mockCall(oracle, abi.encodeWithSelector(IVaultOracle.prices.selector), abi.encode(d18(ppa), d18(pps), true));

        uint128 cap = uint128(bound(p.cap, 1, 1e9 * uint128(10) ** a));
        int256 bps = int256(bound(int256(p.bps), -5_000, 9_000));
        address rec = p.retained && bps > 0 ? address(0) : makeAddr("feeRecipient");
        policy.set(cap, cap, bps, bps, rec);

        uint8 mode = p.hookMode % 4;
        uint256 hA = mode & 1 == 1 ? bound(p.hookA, 1, 1e12 * uint256(10) ** a) : type(uint256).max;
        uint256 hS = mode & 2 == 2 ? bound(p.hookS, 1, 1e12 * uint256(10) ** s) : type(uint256).max;
        hook.set(hA, hS);
        share.setBalance(user, bound(p.bal, 0, 1e13 * uint256(10) ** s));
    }

    function testFuzzDepositAtMaxDeposit(P memory p) public {
        _setup(p);
        uint256 max = v.maxDeposit(user);
        if (max == 0) return;
        vm.prank(user);
        uint256 preview = v.previewDeposit(max);
        vm.prank(user);
        uint256 shares = v.deposit(max, user);
        assertGe(shares, preview, "previewDeposit promised more than the deposit issued");
        assertLe(shares, hook.maxS(), "the deposit issued past the hook's share cap");
    }

    function testFuzzMintAtMaxMint(P memory p) public {
        _setup(p);
        uint256 max = v.maxMint(user);
        if (max == 0) return;
        vm.prank(user);
        uint256 preview = v.previewMint(max);
        vm.prank(user);
        uint256 assets = v.mint(max, user);
        assertLe(assets, preview, "previewMint quoted less than the mint took");
    }

    function testFuzzWithdrawAtMaxWithdraw(P memory p) public {
        _setup(p);
        uint256 max = v.maxWithdraw(user);
        if (max == 0) return;
        vm.prank(user);
        uint256 preview = v.previewWithdraw(max);
        vm.prank(user);
        uint256 shares = v.withdraw(max, user);
        assertLe(shares, preview, "previewWithdraw quoted fewer shares than the withdrawal burned");
        assertLe(shares, share.balanceOf(user), "the withdrawal burned past the balance");
    }

    function testFuzzRedeemAtMaxRedeem(P memory p) public {
        _setup(p);
        uint256 max = v.maxRedeem(user);
        if (max == 0) return;
        vm.prank(user);
        uint256 preview = v.previewRedeem(max);
        vm.prank(user);
        uint256 assets = v.redeem(max, user);
        assertGe(assets, preview, "previewRedeem promised more than the redemption paid");
        assertLe(max, share.balanceOf(user), "maxRedeem reported past the balance");
    }

    /// @dev A hook that admits only an exit of the whole position: the exact-out withdrawal of what the exact-in
    ///      quote pays can burn a share fewer, so `maxWithdraw` reports only what that burn is admitted for.
    function testFuzzWithdrawAtMaxWithdrawWithAnExitMinimum(P memory p) public {
        _setup(p);
        hook.setMinExit(share.balanceOf(user));
        uint256 max = v.maxWithdraw(user);
        if (max == 0) return;
        vm.prank(user);
        v.withdraw(max, user);
    }

    function testFuzzRedeemAtMaxRedeemWithAnExitMinimum(P memory p) public {
        _setup(p);
        hook.setMinExit(share.balanceOf(user));
        uint256 max = v.maxRedeem(user);
        if (max == 0) return;
        vm.prank(user);
        v.redeem(max, user);
    }

    /// @dev A 25% fee to a recipient, rounded up on the exact-in quote, and capacity for exactly the position: redeeming
    ///      the whole 1,000,001 shares pays 750,000, but withdrawing 750,000 burns 1,000,000, which the hook refuses, as
    ///      it does every smaller withdrawal. A route sizing its draw by `withdrawCapacity` then skips the vault.
    function testMaxWithdrawIsNoneWhereOnlyTheWholePositionMayExit() public {
        uint128 held = 1_000_001;
        _setup(
            P({
                decSeed: 3,
                ppa: 1e18,
                pps: 1e18,
                cap: held,
                bps: 2_500,
                retained: false,
                hookA: 0,
                hookS: 0,
                bal: held,
                hookMode: 0
            })
        );
        hook.setMinExit(held);

        vm.prank(user);
        assertEq(v.previewWithdraw(750_000), 1_000_000, "the exact-out withdrawal burns a share fewer");
        assertEq(v.maxWithdraw(user), 0, "no withdrawal meets the minimum");
        assertEq(v.withdrawCapacity(user), 0, "nor does a route's");
        assertEq(v.maxRedeem(user), held, "the whole position redeems");

        vm.prank(user);
        assertEq(v.redeem(held, user), 750_000, "and pays what the exact-in quote gave");
    }

    /// @dev The deposit side: a 25% fee to a recipient and capacity for exactly the hook's minimum investment of
    ///      1,000,001. Depositing it buys 750,000 shares, but minting 750,000 grosses their backing up to 1,000,000,
    ///      which the hook refuses, as it does every smaller mint, so `maxMint` is none while `maxDeposit` admits it.
    function testMaxMintIsNoneWhereOnlyTheMinimumInvestmentMayEnter() public {
        uint128 minimum = 1_000_001;
        _setup(
            P({
                decSeed: 3,
                ppa: 1e18,
                pps: 1e18,
                cap: minimum,
                bps: 2_500,
                retained: false,
                hookA: 0,
                hookS: 0,
                bal: 0,
                hookMode: 0
            })
        );
        hook.setMinEntry(minimum);

        vm.prank(user);
        assertEq(v.previewMint(750_000), 1_000_000, "the exact-out mint presents less than the minimum");
        assertEq(v.maxMint(user), 0, "no mint meets the minimum");
        assertEq(v.maxDeposit(user), minimum, "the minimum deposits");

        vm.prank(user);
        assertEq(v.deposit(minimum, user), 750_000, "and buys what the exact-in quote gave");
    }

    /// @dev A 6-decimal asset under 18-decimal shares, at a price of one and no fee: a position of 10e18 + 1 shares
    ///      carries share dust no asset amount converts back to. `maxRedeem` reports the share bound the hook allowed,
    ///      not a round trip through assets that drops the dust, so a hook admitting only the whole position still
    ///      lets it redeem. No withdrawal burns exactly that many shares, so `maxWithdraw` is none.
    function testMaxRedeemKeepsShareDustUnderAWholePositionMinimum() public {
        uint128 held = 10e18 + 1;
        _setup(
            P({
                decSeed: 0,
                ppa: 1e18,
                pps: 1e18,
                cap: 100e6,
                bps: 0,
                retained: false,
                hookA: 0,
                hookS: 0,
                bal: held,
                hookMode: 0
            })
        );
        hook.setMinExit(held);

        assertEq(v.maxRedeem(user), held, "the whole position redeems, dust included");
        assertEq(v.maxWithdraw(user), 0, "no withdrawal burns the whole position");

        vm.prank(user);
        assertEq(v.redeem(held, user), 10e6, "and pays its worth");
    }
}

/// @dev A rate-limiting instant policy: one window per lane, which the `max*` views report as what is left and the
///      hooks consume by the gross the vault checked against it, grossing an exact-out amount up by its own fee. Only
///      the vault may record against itself, keyed by vault, so an outsider cannot fill a window.
contract WindowPolicy {
    uint128 public constant CAP = 1_000e6;
    uint128 public constant BPS = 100;
    mapping(address vault => uint128) public deposited;
    mapping(address vault => uint128) public redeemed;

    function maxInstantDeposit(address vault, address) external view returns (uint128) {
        return CAP - deposited[vault];
    }

    function maxInstantRedeem(address vault, address) external view returns (uint128) {
        return CAP - redeemed[vault];
    }

    function _fee(uint128 a, bool exactOut) internal pure returns (uint128) {
        if (!exactOut) return uint128(MathLib.mulDiv(a, BPS, 10_000, MathLib.Rounding.Up));
        return uint128(MathLib.mulDiv(a, 10_000, 10_000 - BPS, MathLib.Rounding.Up)) - a;
    }

    function quoteInstantDeposit(address, address, address, uint128 a, bool exactOut)
        external
        view
        returns (int128, address)
    {
        return (int128(_fee(a, exactOut)), address(this));
    }

    function quoteInstantRedeem(address, address, address, uint128 a, bool exactOut)
        external
        view
        returns (int128, address)
    {
        return (int128(_fee(a, exactOut)), address(this));
    }

    function onInstantDeposit(address vault, address, address, uint128 a, bool exactOut) external {
        require(msg.sender == vault, "not the vault");
        deposited[vault] += exactOut ? a + _fee(a, exactOut) : a;
        require(deposited[vault] <= CAP, "window");
    }

    function onInstantRedeem(address vault, address, address, uint128 a, bool exactOut) external {
        require(msg.sender == vault, "not the vault");
        redeemed[vault] += exactOut ? a + _fee(a, exactOut) : a;
        require(redeemed[vault] <= CAP, "window");
    }

    function canCredit(address, address, address) external pure returns (bool) {
        return true;
    }
}

/// @dev Under a policy whose hooks consume its window, every instant entrypoint is checked against the window as it
///      stood before the trade, so two trades fill it (exact-out ones to within a unit) and nothing past it executes.
contract VaultInstantMaxTestWindow is Test {
    PoolId constant POOL = PoolId.wrap(1);
    ShareClassId constant SC = ShareClassId.wrap(bytes16("sc1"));
    AssetId immutable ASSET_ID = newAssetId(0, 1);

    address spoke = address(new IsContract());
    address spokeRegistry = address(new IsContract());
    address oracle = address(new IsContract());
    address escrow = address(new AmpleEscrow());
    WindowPolicy policy = new WindowPolicy();
    MockShareToken share = new MockShareToken(6);
    MockERC20 asset = new MockERC20(6);
    IAsyncVault v;
    address user = makeAddr("user");

    function setUp() public {
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.escrow.selector), abi.encode(escrow));
        share.setHook(address(new CappingHook()));
        v = IAsyncVault(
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
                            instantPolicy: IInstantPolicy(address(policy)),
                            requestPolicy: IRequestPolicy(address(new PerRequestPolicy(true))),
                            liquidityRoute: ILiquidityRoute(address(0)),
                            settlementObserver: ISettlementObserver(address(0))
                        })
                    })
                )
            )
        );
        vm.mockCall(
            spokeRegistry,
            abi.encodeWithSelector(ISpokeRegistry.vaultDetails.selector),
            abi.encode(VaultDetails(POOL, SC, ASSET_ID, address(asset), uint256(0), true))
        );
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
        vm.mockCall(spoke, abi.encodeWithSelector(ISpoke.availableBalanceOf.selector), abi.encode(type(uint128).max));
        vm.mockCall(
            oracle, abi.encodeWithSelector(IVaultOracle.prices.selector), abi.encode(d18(1e18), d18(1e18), true)
        );
        share.setBalance(user, 1e18);
    }

    function testFuzzMintFillsTheWindow(uint128 first) public {
        first = uint128(bound(first, 1, v.maxMint(user)));
        vm.prank(user);
        uint256 assets = v.mint(first, user);
        assertEq(policy.deposited(address(v)), assets, "the hook recorded a different gross than the vault checked");

        uint256 max = v.maxMint(user);
        if (max > 0) {
            vm.prank(user);
            v.mint(max, user);
        }

        // One more unit of exact-out grosses to one or two assets at the 1% fee, so the window can end one short.
        assertApproxEqAbs(policy.deposited(address(v)), policy.CAP(), 1, "the window was left open");

        uint128 left = policy.CAP() - policy.deposited(address(v));
        vm.prank(user);
        vm.expectRevert(IVaultErrors.ExceedsDepositLimits.selector);
        v.mint(left + 1, user);
    }

    function testFuzzWithdrawFillsTheWindow(uint128 first) public {
        // At half an asset a share, a gross in assets and the shares it burns differ.
        vm.mockCall(
            oracle, abi.encodeWithSelector(IVaultOracle.prices.selector), abi.encode(d18(1e18), d18(0.5e18), true)
        );
        first = uint128(bound(first, 1, v.maxWithdraw(user)));
        vm.prank(user);
        uint256 shares = v.withdraw(first, user, user);
        assertEq(
            policy.redeemed(address(v)),
            v.convertToAssets(shares),
            "the hook recorded a different gross than the vault checked"
        );

        uint256 max = v.maxWithdraw(user);
        if (max > 0) {
            vm.prank(user);
            v.withdraw(max, user, user);
        }

        // One more unit of exact-out grosses to one or two assets at the 1% fee, so the window can end one short.
        assertApproxEqAbs(policy.redeemed(address(v)), policy.CAP(), 1, "the window was left open");

        uint128 left = policy.CAP() - policy.redeemed(address(v));
        vm.prank(user);
        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        v.withdraw(left + 1, user, user);
    }

    function testFuzzDepositFillsTheWindow(uint128 first) public {
        first = uint128(bound(first, 100, v.maxDeposit(user)));
        vm.prank(user);
        v.deposit(first, user);

        uint256 max = v.maxDeposit(user);
        if (max >= 100) {
            vm.prank(user);
            v.deposit(max, user);
            assertEq(policy.deposited(address(v)), policy.CAP(), "the window was left open");
        }

        uint128 left = policy.CAP() - policy.deposited(address(v));
        vm.prank(user);
        vm.expectRevert(IVaultErrors.ExceedsDepositLimits.selector);
        v.deposit(left + 1, user);
    }

    function testFuzzRedeemFillsTheWindow(uint128 first) public {
        first = uint128(bound(first, 100, v.maxRedeem(user)));
        vm.prank(user);
        v.redeem(first, user, user);

        uint256 max = v.maxRedeem(user);
        if (max >= 100) {
            vm.prank(user);
            v.redeem(max, user, user);
            assertEq(policy.redeemed(address(v)), policy.CAP(), "the window was left open");
        }

        uint128 left = policy.CAP() - policy.redeemed(address(v));
        vm.prank(user);
        vm.expectRevert(IVaultErrors.ExceedsRedeemLimits.selector);
        v.redeem(left + 1, user, user);
    }
}
