// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {FoundryHarness} from "./FoundryHarness.sol";

/// @dev Drives the transfer ping-pong, the cross-lane round trip and an instant trade by a caller with a settled stake,
///      and asserts each ran to its checks, so a setup change that turns one into a silent return fails here, and a src
///      mutation can be shown to fail them.
contract LaneCandidatesReachability is FoundryHarness {
    function testPingPong_deposit() public {
        _pingPong(true);
    }

    function testPingPong_redeem() public {
        _pingPong(false);
    }

    /// @dev Both window vaults, one or two transfers, the part settlements fills or cancellations by the seed's bits.
    ///      A redemption starts from a deposit round filled in full, so the contributors hold shares.
    function _pingPong(bool isDeposit) internal {
        uint256 reached;
        for (uint256 s; s < 8; s++) {
            uint256 v = s % 2;
            uint256 seed = uint256(keccak256(abi.encode(s, isDeposit)));
            if (!isDeposit) flow_sharedProRata(s, v, seed, seed - seed % 4, true);
            uint256 before = ok["adv_transferPingPong"];
            adv_transferPingPong(s, v, seed, seed + s, isDeposit);
            reached += ok["adv_transferPingPong"] - before;
            // The contributors claim what the ping-pong left them, so the next round starts clean
            for (uint256 a; a < actors.length; a++) {
                _claimAll(vaults[v == 0 ? 1 : 4], actors[a], 1);
            }
        }
        assertGt(reached, 1, "unreachable: adv_transferPingPong");
        _assertNoFailures();
        assertProperties();
    }

    function testCrossLaneRoundTrip() public {
        uint256 reached;
        for (uint256 s; s < 8; s++) {
            uint256 before = ok["flow_crossLaneRoundTrip"];
            flow_crossLaneRoundTrip(s, s % 2 == 0, (20 + s) * ONE_ASSET, s / 2 % 2 == 0);
            reached += ok["flow_crossLaneRoundTrip"] - before;
        }
        assertGt(reached, 3, "unreachable: flow_crossLaneRoundTrip");
        _assertNoFailures();
        assertProperties();
    }

    /// @dev A controller with a part-filled deposit on the basin vault redeems instantly, so the async check judges the
    ///      call with the caller holding a live stake on the acting vault.
    function testInstantTradeWithALiveStake() public {
        address actor = actors[0];
        flow_deposit(0, 0, 500 * ONE_ASSET, 1);
        (bool requested, uint256 id) = _requestDeposit(actor, actor, 3, 100 * ONE_ASSET);
        assertTrue(requested, "the deposit request was refused");
        assertTrue(_settle(Req(3, id, true), 3), "the deposit was not filled in part");
        uint256 judged = ghost_instantStakesJudged;
        vault_instantRedeem(0, true, 3 * ONE_SHARE + 1, false);
        assertEq(ghost_instantStakesJudged, judged + 1, "the instant redemption was not judged with the stake");
        _assertNoFailures();
        assertProperties();
    }

    function testFuzzLaneCandidates(uint256 a, uint256 b, uint256 c, uint256 d, bool dep, bool which) public {
        if (which) adv_transferPingPong(a, b, c, d, dep);
        else flow_crossLaneRoundTrip(a, dep, c, d % 2 == 0);
        _assertNoFailures();
        assertProperties();
    }
}
