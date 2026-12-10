// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ERC20} from "../../../../src/misc/ERC20.sol";
import {IERC20} from "../../../../src/misc/interfaces/IERC20.sol";

import {ShareClassId} from "../../../../src/core/types/ShareClassId.sol";
import {IEscrow} from "../../../../src/core/spoke/interfaces/IEscrow.sol";

/// @dev A plain ERC-20 that, while armed, notes the share supply and the escrow's holding at every transfer into
///      or out of one escrow. It only reads, never calls back into the protocol, so it stays a plain ERC-20 to
///      the vault.
contract RecordingERC20 is ERC20 {
    struct Mark {
        bool inflow;
        uint128 total;
        uint128 value;
        uint128 supply;
    }

    address internal _watched;
    IERC20 internal _share;
    ShareClassId internal _scId;
    uint256 internal _count;
    // Indexed rather than pushed: slots written by an earlier trade are rewritten, never cleared and refilled
    mapping(uint256 => Mark) internal _marks;

    constructor(uint8 decimals_) ERC20(decimals_) {}

    function arm(address escrow, IERC20 share, ShareClassId scId) external auth {
        _watched = escrow;
        _share = share;
        _scId = scId;
        _count = 0;
    }

    function disarm() external auth returns (Mark[] memory marks) {
        _watched = address(0);
        marks = new Mark[](_count);
        for (uint256 i; i < marks.length; i++) {
            marks[i] = _marks[i];
        }
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        _mark(msg.sender, to, value);
        return super.transfer(to, value);
    }

    function _transferFrom(address sender, address from, address to, uint256 value) internal override returns (bool) {
        _mark(from, to, value);
        return super._transferFrom(sender, from, to, value);
    }

    function _mark(address from, address to, uint256 value) internal {
        address watched = _watched;
        if (watched == address(0) || (from != watched && to != watched)) return;
        (uint128 total,) = IEscrow(watched).holding(_scId, address(this), 0);
        _marks[_count++] = Mark(to == watched, total, _saturate(value), _saturate(_share.totalSupply()));
    }

    function _saturate(uint256 x) internal pure returns (uint128) {
        return x > type(uint128).max ? type(uint128).max : uint128(x);
    }
}
