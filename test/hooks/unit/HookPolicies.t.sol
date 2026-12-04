// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {HookPolicies} from "../../../src/token/hooks/HookPolicies.sol";
import {Access} from "../../../src/token/hooks/interfaces/IShareTokenHook.sol";

import "forge-std/Test.sol";

import {Role} from "../../../src/token/interfaces/IRoleHook.sol";

contract HookPoliciesTest is Test {
    uint8 constant N = uint8(Access.Nobody);
    uint8 constant M = uint8(Access.Members);
    uint8 constant Y = uint8(Access.Anyone);

    function _policy(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e) internal pure returns (HookPolicies.Policy memory) {
        return HookPolicies.Policy(Access(a), Access(b), Access(c), Access(d), Access(e));
    }

    function _assertPolicy(uint16 mask, HookPolicies.Policy memory p) internal pure {
        assertEq(uint8(HookPolicies.access(mask, Role.Entry)), uint8(p.entry), "entry");
        assertEq(uint8(HookPolicies.access(mask, Role.Transfer)), uint8(p.transfer), "transfer");
        assertEq(uint8(HookPolicies.access(mask, Role.Exit)), uint8(p.exit), "exit");
        assertEq(uint8(HookPolicies.access(mask, Role.Burn)), uint8(p.burn), "burn");
        assertEq(uint8(HookPolicies.access(mask, Role.Payout)), uint8(p.payout), "payout");
        assertEq(uint8(HookPolicies.access(mask, Role.Refund)), Y, "refund, which every mask admits anyone to");
    }

    /// @dev What a policy encodes reads back role by role.
    function testEncodeReadsBackEveryRole(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e) public pure {
        HookPolicies.Policy memory p = _policy(a % 3, b % 3, c % 3, d % 3, e % 3);
        uint16 mask = HookPolicies.encode(p);

        assertTrue(HookPolicies.isValid(mask));
        _assertPolicy(mask, p);
    }

    function testAMaskWithAnUnknownAccessOrStrayBitsIsInvalid() public pure {
        assertFalse(HookPolicies.isValid(3), "entry = 3 is no Access");
        assertFalse(HookPolicies.isValid(uint16(3) << 8), "payout = 3 is no Access");
        assertFalse(HookPolicies.isValid(uint16(1) << 10), "a bit above the five fields, where refund would be");
    }

    /// @dev The zero value admits nobody, so a role a mask leaves out fails closed; only a refund still passes.
    function testTheEmptyMaskAdmitsNobody() public pure {
        assertEq(N, 0);
        assertTrue(HookPolicies.isValid(0));
        _assertPolicy(0, _policy(N, N, N, N, N));
    }

    function testTheFourOriginalPresetsAskWhatTheyAlwaysDid() public pure {
        _assertPolicy(HookPolicies.freezeOnly(), _policy(Y, Y, Y, Y, Y));
        _assertPolicy(HookPolicies.redemptionRestrictions(), _policy(Y, Y, M, Y, Y));
        _assertPolicy(HookPolicies.freelyTransferable(), _policy(M, Y, M, M, M));
        _assertPolicy(HookPolicies.fullRestrictions(), _policy(M, M, M, Y, M));
    }

    function testDepositOnlyAdmitsNobodyToTransferOrExit() public pure {
        _assertPolicy(HookPolicies.depositOnly(), _policy(M, N, N, Y, M));
    }
}
