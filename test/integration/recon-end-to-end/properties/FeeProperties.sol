// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {IERC20} from "../../../../src/misc/interfaces/IERC20.sol";

import {IEscrow} from "../../../../src/core/spoke/interfaces/IEscrow.sol";

import {IAsyncVault, REASON_REDEEM} from "../../../../src/vaults/interfaces/IAsyncVault.sol";

import {RecordingERC20} from "../mocks/RecordingERC20.sol";

import {Asserts} from "@chimera/Asserts.sol";
import {BeforeAfter} from "../BeforeAfter.sol";

/// @notice The instant lane's fee, conserved: what the caller gives up is what the escrow books plus what the fee
///         recipient is paid, and what the recipient is paid is what the policy quotes.
/// @dev    Checked per action by the instant handlers (`_feeBegin`, `_feeEnd`), under the reserve policy, which never
///         rebates, so the recipient's balance only rises. A fee with no recipient is retained: nothing reaches the
///         recipient and the escrow books everything the caller paid. Actions that draw on or feed pool C's vault
///         through a route are not checked, since that vault's own fee reaches the same recipient inside the call;
///         the recipient's movement there is booked in `ghost_feeUncovered`.
abstract contract FeeProperties is BeforeAfter, Asserts {
    struct FeeProbe {
        bool armed;
        uint256 recipientBefore;
        uint256 holdingBefore;
        uint256 poolCSupply;
        uint256 callerAssets;
        uint256 receiverAssets;
        // Carried here to spare `_instantTrade`'s stack: the exit's cash, the async state and the transfer order,
        // judged elsewhere
        ExitProbe cash;
        AsyncPrint lanes;
        bool ordered;
        uint128 orderTotal;
        uint128 available;
    }

    /// @dev The whole sequence: what the recipient received in checked actions is exactly what the policy quoted for
    ///      them, and its balance is those receipts plus what moved it outside them.
    function property_feeRecipientReceivedTheQuotedFees() public {
        eq(ghost_feeReceived, ghost_feeQuoted, "the fee recipient received other than the sum of the quoted fees");
        t(
            int256(usdc.balanceOf(FEE_RECIPIENT)) == int256(ghost_feeReceived) + ghost_feeUncovered,
            "the fee recipient's balance != its receipts"
        );
    }

    /// @dev A call that settles a request or claims one pays the recipient nothing of its own: no instant lane takes
    ///      part in it. The recipient is paid there only where an action went unchecked (one not under the reserve
    ///      policy, or one the recipient is a party to) or where pool C's shares moved, since a route draws on or feeds
    ///      pool C's vault, whose own fee reaches the recipient inside the call. Any other payout is in a path no
    ///      per-action check judges. A handler that trades instantly through a router is not told apart, so it is not
    ///      judged here.
    function _checkFeeGap(int256 gap) internal override {
        if (gap == 0 || !_feeNoInstantInCall || _feeSkippedInCall || shareC.totalSupply() != _feePoolCSupplyBefore) {
            return;
        }
        t(false, "the fee recipient was paid outside a checked instant action");
    }

    function _feeBegin(IAsyncVault vault, address caller, address receiver) internal returns (FeeProbe memory p) {
        p.armed = address(vault.instantPolicy()) == address(reserveInstantPolicy) && caller != FEE_RECIPIENT
            && receiver != FEE_RECIPIENT;
        if (!p.armed) {
            _feeSkippedInCall = true;
            return p;
        }
        p.recipientBefore = usdc.balanceOf(FEE_RECIPIENT);
        (p.holdingBefore,) = _escrow(poolA).holding(scA, address(usdc), 0);
        p.poolCSupply = shareC.totalSupply();
        p.callerAssets = usdc.balanceOf(caller);
        p.receiverAssets = usdc.balanceOf(receiver);
    }

    /// @dev `flag` is `byShares` on the deposit side and `byAssets` on the redeem side, `amount` what the call named.
    function _feeEnd(
        FeeProbe memory p,
        IAsyncVault vault,
        address caller,
        address receiver,
        uint256 amount,
        bool flag,
        bool isDeposit
    ) internal {
        if (!p.armed) return;
        if (shareC.totalSupply() != p.poolCSupply) {
            _feeSkippedInCall = true;
            return;
        }

        uint256 recipientAfter = usdc.balanceOf(FEE_RECIPIENT);
        t(recipientAfter >= p.recipientBefore, "an instant action took assets from the fee recipient");
        uint256 received = _floorSub(recipientAfter, p.recipientBefore);

        (address recipient,,,,,,) = reserveInstantPolicy.config(address(vault));
        uint256 quoted;
        if (recipient != address(0)) {
            quoted = isDeposit
                ? _depositQuote(p, vault, caller, receiver, amount, flag, received)
                : _redeemQuote(p, vault, caller, receiver, flag, received);
        }
        if (isDeposit) _depositIsConserved(p, caller, received);
        eq(received, quoted, "the fee recipient was not paid the quoted fee");

        ghost_feeReceived += received;
        ghost_feeQuoted += quoted;
        _feeCoveredInCall += received;
    }

    /// @dev What the caller paid is what the escrow booked plus the fee paid out, a retained fee being booked.
    function _depositIsConserved(FeeProbe memory p, address caller, uint256 received) internal {
        uint256 paid = _floorSub(p.callerAssets, usdc.balanceOf(caller));
        (uint256 holding,) = _escrow(poolA).holding(scA, address(usdc), 0);
        eq(paid, _floorSub(holding, p.holdingBefore) + received, "a deposit's payment != escrowed + fee paid");
    }

    /// @dev The escrow and the reservations around an instant exit, read by `_exitIsCash`.
    struct ExitProbe {
        bool armed;
        uint128 total;
        uint128 reserved;
        uint128 receivable;
        bytes32 reservations;
        uint128 available;
        uint256 receiverAssets;
        uint256 recipientAssets;
    }

    function _exitBegin(IAsyncVault vault, address receiver) internal view returns (ExitProbe memory p) {
        p.armed =
            !rehearsing && address(vault.instantPolicy()) == address(reserveInstantPolicy) && receiver != FEE_RECIPIENT;
        if (!p.armed) return p;
        (p.total, p.reserved) = _escrow(poolA).holding(scA, address(usdc), 0);
        p.receivable = basinRoute.receivable(address(vault));
        p.reservations = _reservationPrint();
        p.available = spoke.availableBalanceOf(poolA, scA, address(usdc), 0);
        p.receiverAssets = usdc.balanceOf(receiver);
        p.recipientAssets = usdc.balanceOf(FEE_RECIPIENT);
    }

    /// @dev An instant exit takes from the escrow exactly the payout and the charged fee, less what the route delivered,
    ///      and reserves or releases nothing: every keyed reservation is where it was, and a covered escrow stays covered.
    ///      No exit goes through an over-reserved escrow, which has no available balance and draws on no route. The
    ///      route delivers only what the available balance cannot pay, whichever route and however it sources it; on
    ///      the basin vault the receivable books it.
    function _exitIsCash(ExitProbe memory p, IAsyncVault vault, address receiver) internal {
        if (!p.armed) return;
        (uint128 total, uint128 reserved) = _escrow(poolA).holding(scA, address(usdc), 0);
        t(p.reserved <= p.total, "an instant exit went through an over-reserved escrow");
        eq(reserved, p.reserved, "an instant exit moved the escrow's reserved total");
        t(_reservationPrint() == p.reservations, "an instant exit moved a keyed reservation");
        t(reserved <= total, "an instant exit left a covered escrow over-reserved");
        uint256 paid = _floorSub(usdc.balanceOf(receiver), p.receiverAssets)
            + _floorSub(usdc.balanceOf(FEE_RECIPIENT), p.recipientAssets);
        uint256 routed = paid > p.available ? paid - p.available : 0;
        t(
            int256(uint256(total)) - int256(uint256(p.total)) + int256(paid) == int256(routed),
            "an instant exit took from the escrow other than its payout and fee less the route's delivery"
        );
        if (address(vault.liquidityRoute()) == address(basinRoute)) {
            eq(
                _floorSub(basinRoute.receivable(address(vault)), p.receivable),
                routed,
                "the basin booked other than the route's delivery"
            );
        }
    }

    function _orderBegin(FeeProbe memory p) internal {
        if (rehearsing) return;
        p.ordered = true;
        IEscrow escrow = _escrow(poolA);
        (p.orderTotal,) = escrow.holding(scA, address(usdc), 0);
        p.available = spoke.availableBalanceOf(poolA, scA, address(usdc), 0);
        usdc.arm(address(escrow), IERC20(address(shareA)), scA);
    }

    /// @dev An instant deposit under the reserve policy fills the escrow's free balance up to the lane's reserve and
    ///      no further: it never leaves more available than the reserve, or than was available already.
    function _reserveCapped(FeeProbe memory p, IAsyncVault vault) internal {
        if (!p.ordered || address(vault.instantPolicy()) != address(reserveInstantPolicy)) return;
        (,,,,,, uint128 maxReserve) = reserveInstantPolicy.config(address(vault));
        lte(
            spoke.availableBalanceOf(poolA, scA, address(usdc), 0),
            maxReserve > p.available ? maxReserve : p.available,
            "an instant deposit filled the escrow past the lane's reserve"
        );
    }

    /// @dev Effects before interactions on the instant lanes: every USDC transfer into the escrow on a deposit already
    ///      sees the shares issued and the whole escrowed amount in the holding, and every transfer out of it on a
    ///      redemption already sees the shares burnt. Transfers the other way are the route's and are not judged.
    function _orderEnd(FeeProbe memory p, bool success, bool isDeposit) internal {
        if (!p.ordered) return;
        RecordingERC20.Mark[] memory marks = usdc.disarm();
        if (!success) return;
        uint256 supply = shareA.totalSupply();
        uint256 escrowIn;
        uint256 judged;
        for (uint256 i; i < marks.length; i++) {
            if (marks[i].inflow == isDeposit) escrowIn += marks[i].value;
        }
        for (uint256 i; i < marks.length; i++) {
            if (marks[i].inflow != isDeposit) continue;
            judged++;
            eq(marks[i].supply, supply, "an instant trade moved assets through the escrow before its shares moved");
            if (isDeposit) {
                eq(marks[i].total, p.orderTotal + escrowIn, "an instant deposit paid the escrow before noting it");
            }
        }
        t(judged != 0, "an instant trade moved no asset through the escrow");
    }

    /// @dev Every keyed USDC reservation in pool A's escrow: each vault's redeem reason and each tracked deposit key.
    function _reservationPrint() internal view returns (bytes32 h) {
        IEscrow escrow = _escrow(poolA);
        for (uint256 v; v < vaults.length; v++) {
            h = keccak256(abi.encode(h, escrow.reservedBy(scA, address(vaults[v]), REASON_REDEEM, address(usdc), 0)));
        }
        for (uint256 i; i < reqs.length; i++) {
            if (!reqs[i].isDeposit) continue;
            address vault = address(vaults[reqs[i].vault]);
            h = keccak256(
                abi.encode(
                    h, escrow.reservedBy(scA, vault, _depositReason(uint96(reqs[i].requestId)), address(usdc), 0)
                )
            );
        }
    }

    /// @dev The policy's fee on what the deposit named: the assets, or for a mint the shares' value, which is what
    ///      the caller paid less the fee.
    function _depositQuote(
        FeeProbe memory p,
        IAsyncVault vault,
        address caller,
        address receiver,
        uint256 amount,
        bool byShares,
        uint256 received
    ) internal view returns (uint256) {
        uint256 base = byShares ? _floorSub(_floorSub(p.callerAssets, usdc.balanceOf(caller)), received) : amount;
        (int128 fee,) =
            reserveInstantPolicy.quoteInstantDeposit(address(vault), caller, receiver, uint128(base), byShares);
        return uint256(int256(fee));
    }

    /// @dev The policy's fee on what the redemption named: the payout for a withdraw, the payout and the fee, which
    ///      is the shares' value, for a redeem.
    function _redeemQuote(
        FeeProbe memory p,
        IAsyncVault vault,
        address caller,
        address receiver,
        bool byAssets,
        uint256 received
    ) internal view returns (uint256) {
        uint256 payout = _floorSub(usdc.balanceOf(receiver), p.receiverAssets);
        uint256 base = byAssets ? payout : payout + received;
        (int128 fee,) =
            reserveInstantPolicy.quoteInstantRedeem(address(vault), caller, receiver, uint128(base), byAssets);
        return uint256(int256(fee));
    }
}
