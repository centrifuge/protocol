// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {FoundryHarness} from "./FoundryHarness.sol";

/// @dev Drives the retained cancellation on both sides, and shows the router's one permitted write lands on the slot
///      the write check allows, so a setup change that turns either into a silent pass fails here.
contract StandaloneCandidatesReachability is FoundryHarness {
    function testTheRouterGasLimitIsItsOnlyWrite() public {
        hub_setExtraGas(123_456);
        (, bytes32[] memory writes) = vm.accesses(address(vaultRouter));
        assertEq(writes.length, 1, "the gas limit wrote other than one router slot");
        assertEq(writes[0], keccak256(abi.encode(poolA, ROUTER_GAS_LIMIT_SLOT)), "the gas limit slot moved");
        assertEq(vaultRouter.extraGasLimit(poolA), 123_456);
        _assertNoFailures();
        assertProperties();
    }

    function testRetainedCancelReachesBothSides() public {
        for (uint256 a; a < 3; a++) {
            flow_deposit(a, 0, 5_000 * ONE_ASSET, a + 1);
        }
        uint256[2] memory reached;
        for (uint256 round; round < 3; round++) {
            for (uint256 v; v < vaults.length; v++) {
                for (uint256 a; a < 3; a++) {
                    vault_requestDeposit(a, a, v, (10 + round) * ONE_ASSET);
                    vault_requestRedeem(a, a, v, (round + 1) * ONE_SHARE);
                }
            }
            hub_warp(1 hours);
            for (uint256 s; s < 12; s++) {
                uint256 deposits = _cancelled(true);
                uint256 redeems = _cancelled(false);
                hub_cancelRetained(s * 7 + round, s * 1e17, s * 31, s % 3 == 0);
                if (_cancelled(true) > deposits) reached[0]++;
                if (_cancelled(false) > redeems) reached[1]++;
            }
        }
        assertGt(reached[0], 1, "unreachable: hub_cancelRetained on a deposit");
        assertGt(reached[1], 1, "unreachable: hub_cancelRetained on a redemption");
        _assertNoFailures();
        assertProperties();
    }

    /// @dev Donations to both routes, in both units, survive the route exit and the basin draw that follow them.
    function testDonationsSurviveTheRoutesDraws() public {
        for (uint256 a; a < 3; a++) {
            flow_deposit(a, 2, 5_000 * ONE_ASSET, a + 1);
            flow_deposit(a, 3, 5_000 * ONE_ASSET, a + 1);
        }
        uint256 exits;
        uint256 draws;
        for (uint256 s; s < 6; s++) {
            route_donate((s + 1) * ONE_ASSET, uint8(s % 3));
            uint256 exitsBefore = ok["flow_routeExit"];
            uint256 drawsBefore = ok["flow_basinDrawAndRepay"];
            flow_routeExit(s, uint128((50 + s) * ONE_ASSET));
            flow_basinDrawAndRepay(s, uint128((50 + s) * ONE_ASSET));
            exits += ok["flow_routeExit"] - exitsBefore;
            draws += ok["flow_basinDrawAndRepay"] - drawsBefore;
        }
        assertGt(ghost_routeDonatedAssets[address(vaultRoute)], 0, "unreachable: a USDC donation to the vault route");
        assertGt(ghost_routeDonatedAssets[address(basinRoute)], 0, "unreachable: a USDC donation to the basin route");
        assertGt(ghost_routeDonatedShares, 0, "unreachable: a pool C share donation");
        assertGt(exits, 0, "unreachable: flow_routeExit after a donation");
        assertGt(draws, 0, "unreachable: flow_basinDrawAndRepay after a donation");
        _assertNoFailures();
        assertProperties();
    }

    /// @dev A claim pushed for a controller that enabled the router: refused to a stranger or an outsider, paid to
    ///      the controller.
    function testRouterClaimForGoesOnlyToTheController() public {
        for (uint256 a; a < 3; a++) {
            vault_requestDeposit(a, a, 0, (100 + a) * ONE_ASSET);
        }
        for (uint256 i; i < 6; i++) {
            hub_fulfill(i, 0, true);
        }
        for (uint256 a; a < 3; a++) {
            router_claimFor(a, 1, false);
            router_claimFor(a, 2, false);
            router_claimFor(a, 0, false);
        }
        assertEq(reverted["router_claimFor"], 6, "a pushed claim to another receiver went through");
        assertEq(ok["router_claimFor"], 3, "unreachable: router_claimFor to the controller");
        _assertNoFailures();
        assertProperties();
    }

    function _cancelled(bool isDeposit) internal view returns (uint256 sum) {
        for (uint256 v; v < vaults.length; v++) {
            sum += ghost_cancelledGross[address(vaults[v])][isDeposit];
        }
    }
}
