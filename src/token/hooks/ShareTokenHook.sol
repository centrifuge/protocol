// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {HookPolicies} from "./HookPolicies.sol";
import {IFreezable} from "./interfaces/IFreezable.sol";
import {IMemberlist} from "./interfaces/IMemberlist.sol";
import {IShareTokenHook, Access} from "./interfaces/IShareTokenHook.sol";
import {UpdateRestrictionType, UpdateRestrictionMessageLib} from "./libraries/UpdateRestrictionMessageLib.sol";

import {Auth} from "../../misc/Auth.sol";
import {IAuth} from "../../misc/interfaces/IAuth.sol";
import {CastLib} from "../../misc/libraries/CastLib.sol";
import {IERC165} from "../../misc/interfaces/IERC7575.sol";
import {BitmapLib} from "../../misc/libraries/BitmapLib.sol";

import {PoolId} from "../../core/types/PoolId.sol";
import {ISpoke} from "../../core/spoke/interfaces/ISpoke.sol";
import {ShareClassId} from "../../core/types/ShareClassId.sol";
import {IManagerCallFromHub} from "../../core/utils/interfaces/IManagerCall.sol";
import {IEscrowProvider} from "../../core/spoke/factories/interfaces/IEscrowFactory.sol";
import {ISpokeRegistry, VaultDetails} from "../../core/spoke/interfaces/ISpokeRegistry.sol";

import {IRoot} from "../../admin/interfaces/IRoot.sol";

import {IShareToken} from "../interfaces/IShareToken.sol";
import {ITransferHook, HookData} from "../interfaces/ITransferHook.sol";
import {IRoleHook, Role, RoleCheck, Effect} from "../interfaces/IRoleHook.sol";

/// @title  ShareTokenHook
/// @notice A share token's restrictions: a memberlist and account freezes, answered for every transfer and every
///         role check a vault asks. Deployed with a `Policy` saying who each role admits (anyone, members or nobody),
///         usually one of `HookPolicies`; a hook with a rule of its own extends it.
/// @dev    A user's hook data (`IShareToken.hookDataOf`) lives in the token and survives a pool swapping one hook for
///         another, so every hook built on this one shares its layout:
///         - bits 127-64: membership valid-until date
///         - bits 63-8: an extension's own fields, where it does not give a bit another hook uses a new meaning
///         - bits 7-1: reserved for this hook's own flags
///         - bit 0: frozen
///
///         An extension's hook points, each called with `super` first:
///         - `_canHandOver`: a rule between the two parties of a hand-over, for transfers and role checks alike
///         - `_afterTransfer`: spending what a rule allowed, once a transfer is accepted
///         - `_afterRoles`: spending what a rule allowed, once a vault action's role checks are accepted
///         - `_isMember`: where membership comes from
///         - `_qualifies`: what a role asks of one party
///         - `_isProtocolContract`: which contracts count as endorsed: unfreezable, and admitted to take shares
///         - `_updateRestriction`: the update messages it adds
contract ShareTokenHook is Auth, IMemberlist, IFreezable, IManagerCallFromHub, IShareTokenHook {
    using BitmapLib for *;
    using HookPolicies for uint16;
    using CastLib for bytes32;
    using UpdateRestrictionMessageLib for *;

    uint8 public constant FREEZE_BIT = 0;
    uint8 internal constant FIRST_EXTENSION_BIT = 8;
    uint8 internal constant VALID_UNTIL_OFFSET = 64;

    IRoot public immutable root;
    uint16 public immutable policy;
    ISpoke public immutable spoke;
    address public immutable envoy;
    address public immutable crosschainSource;
    ISpokeRegistry public immutable spokeRegistry;
    IEscrowProvider public immutable escrowProvider;

    mapping(address token => mapping(address account => bool)) public manager;

    constructor(
        address root_,
        address envoy_,
        address spokeRegistry_,
        address spoke_,
        address crosschainSource_,
        address deployer,
        address escrowProvider_,
        uint16 policy_
    ) Auth(deployer) {
        require(spoke_ != crosschainSource_ && HookPolicies.isValid(policy_), InvalidInputs());

        root = IRoot(root_);
        envoy = envoy_;
        spokeRegistry = ISpokeRegistry(spokeRegistry_);
        spoke = ISpoke(spoke_);
        crosschainSource = crosschainSource_;
        escrowProvider = IEscrowProvider(escrowProvider_);
        policy = policy_;
    }

    modifier authOrManager(address token) {
        require(wards[msg.sender] == 1 || manager[token][msg.sender], IAuth.NotAuthorized());
        _;
    }

    //----------------------------------------------------------------------------------------------
    // Management
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IManagerCallFromHub
    /// @dev The share class id is encoded in `payload` (fromHub carries no scId).
    function fromHub(PoolId poolId, bytes calldata payload) external payable virtual {
        require(msg.sender == envoy, NotEnvoy());
        require(msg.value == 0, UnexpectedValue());

        (, uint8 kind) = abi.decode(payload, (bytes16, uint8));
        require(kind == uint8(TrustedCall.UpdateHookManager), UnknownTrustedCall());
        (bytes16 scId,, bytes32 party, bool allowed) = abi.decode(payload, (bytes16, uint8, bytes32, bool));

        address token = address(spokeRegistry.shareToken(poolId, ShareClassId.wrap(scId)));
        require(token != address(0), ShareTokenDoesNotExist());

        address manager_ = party.toAddress();
        manager[token][manager_] = allowed;
        emit UpdateHookManager(token, manager_, allowed);
    }

    /// @inheritdoc ITransferHook
    function updateRestriction(address token, bytes memory payload) external virtual auth {
        UpdateRestrictionType kind = payload.updateRestrictionType();

        if (kind == UpdateRestrictionType.Member) {
            UpdateRestrictionMessageLib.UpdateRestrictionMember memory m = payload.deserializeUpdateRestrictionMember();
            return updateMember(token, m.user.toAddress(), m.validUntil);
        }
        if (kind == UpdateRestrictionType.Freeze) {
            return freeze(token, payload.deserializeUpdateRestrictionFreeze().user.toAddress());
        }
        if (kind == UpdateRestrictionType.Unfreeze) {
            return unfreeze(token, payload.deserializeUpdateRestrictionUnfreeze().user.toAddress());
        }
        _updateRestriction(token, kind, payload);
    }

    /// @dev Override to handle the update types a hook adds to `UpdateRestrictionType`, calling `super` for the rest.
    ///      The base refuses every other type.
    function _updateRestriction(
        address, /* token */
        UpdateRestrictionType, /* kind */
        bytes memory /* payload */
    )
        internal
        virtual
    {
        revert InvalidUpdate();
    }

    /// @inheritdoc IFreezable
    function freeze(address token, address user) public virtual authOrManager(token) {
        require(user != address(0), CannotFreezeZeroAddress());
        require(!_isProtocolContract(user), EndorsedUserCannotBeFrozen());
        require(!isShareClassVault(token, user), VaultCannotBeFrozen());

        _setHookBit(token, user, FREEZE_BIT, true);

        emit Freeze(token, user);
    }

    /// @inheritdoc IFreezable
    function unfreeze(address token, address user) public virtual authOrManager(token) {
        _setHookBit(token, user, FREEZE_BIT, false);

        emit Unfreeze(token, user);
    }

    /// @inheritdoc IMemberlist
    function updateMember(address token, address user, uint64 validUntil) public virtual authOrManager(token) {
        require(block.timestamp <= validUntil, InvalidValidUntil());
        require(!root.endorsed(user), EndorsedUserCannotBeUpdated());

        IShareToken(token).setHookData(user, _withValidUntil(IShareToken(token).hookDataOf(user), validUntil));

        emit UpdateMember(token, user, validUntil);
    }

    //----------------------------------------------------------------------------------------------
    // Callbacks
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc ITransferHook
    function onERC20Transfer(address from, address to, uint256 value, HookData calldata hookData)
        external
        virtual
        returns (bytes4)
    {
        require(checkERC20Transfer(from, to, value, hookData), TransferBlocked());
        _afterTransfer(msg.sender, from, to, value, hookData);
        return ITransferHook.onERC20Transfer.selector;
    }

    /// @dev Runs once the transfer callback has accepted a movement, with the token that called. The reference hook
    ///      keeps no state, so it does nothing; a hook whose rule spends something on a movement (a clearance, an
    ///      allowance) does it here, and decides in `_canHandOver`, so the view twin and the callback cannot disagree.
    ///      A vault action's shares never move between the two parties its role checks name (a redeem request moves
    ///      them owner -> escrow through an auth transfer, a request transfer moves none), so this never sees that
    ///      pair: spend on vault actions in `_afterRoles`.
    function _afterTransfer(
        address, /* token */
        address, /* from */
        address, /* to */
        uint256, /* value */
        HookData calldata /* data */
    )
        internal
        virtual {}

    /// @inheritdoc ITransferHook
    function onERC20AuthTransfer(
        address, /* sender */
        address, /* from */
        address, /* to */
        uint256, /* value */
        HookData calldata /* hookData */
    )
        external
        pure
        virtual
        returns (bytes4)
    {
        return ITransferHook.onERC20AuthTransfer.selector;
    }

    /// @inheritdoc IRoleHook
    function onRoles(address token, RoleCheck[] calldata checks) external virtual returns (bytes4) {
        require(checkRoles(token, checks), TransferBlocked());
        _afterRoles(token, checks);
        return IRoleHook.onRoles.selector;
    }

    /// @dev Runs once `onRoles` has accepted a vault action's checks. The reference hook keeps no state, so it does
    ///      nothing; a hook whose rule spends something on a vault action does it here, and decides in `checkRole` or
    ///      `_canHandOver`. What it has to handle:
    ///      - Any caller reaches it, with a `token` and checks of its choosing: spend only after
    ///        `isShareClassVault(token, msg.sender)`.
    ///      - One action can ask several checks over the same shares (a deposit claim asks two), so charge once per
    ///        action, not once per check.
    ///      - Only what a vault asks through `onRoles` reaches it. A check asked through a view, such as
    ///        `VaultRouter.deposit`'s check of the payer, charges no one, and the vault's own check of a relayed
    ///        action names the relay, an endorsed contract, as the source.
    function _afterRoles(
        address, /* token */
        RoleCheck[] calldata /* checks */
    )
        internal
        virtual {}

    //----------------------------------------------------------------------------------------------
    // Decision
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc ITransferHook
    function checkERC20Transfer(address from, address to, uint256 value, HookData calldata hookData)
        public
        view
        virtual
        returns (bool)
    {
        return _decide(msg.sender, leg(msg.sender, from, to), from, to, value, hookData);
    }

    /// @inheritdoc IShareTokenHook
    /// @dev The first case that matches decides, in this order: a mint, a release from an escrow, the spoke's pull
    ///      from a vault of `token`'s share class, the spoke's burn, any other burn. What falls through to
    ///      `Transfer`: a mint to the cross-chain source, and a burn from it.
    function leg(address token, address from, address to) public view virtual returns (Kind) {
        if (from == address(0) && to != crosschainSource) return Kind.Mint;
        if (to != address(0) && isEscrow(from)) return Kind.Release;
        if (to == address(spoke) && isShareClassVault(token, from)) return Kind.Fulfill;
        if (to == address(0)) {
            if (from == address(spoke)) return Kind.Fulfill;
            if (from != crosschainSource) return Kind.Burn;
        }
        return Kind.Transfer;
    }

    // forgefmt: disable-next-item
    /// @dev The decision on a share movement of `value`, one case per kind. `Fulfill` and `Burn` have no receiving
    ///      side, so each is decided on `from` alone; the others hand over to `to`, under the role the kind maps to.
    ///      A kind not listed is refused. Override and call `super` to add a rule on a kind of movement.
    function _decide(address token, Kind kind, address from, address to, uint256 value, HookData memory data)
        internal
        view
        virtual
        returns (bool)
    {
        if (kind == Kind.Fulfill)  return !_isFrozenAndNotExempt(token, data.from, from);
        if (kind == Kind.Burn)     return _qualifies(token, Role.Burn, data.from, from);
        if (kind == Kind.Transfer) return _canHandOver(token, Role.Transfer, data, from, to, value);
        if (kind == Kind.Mint)     return _canHandOver(token, Role.Entry, data, from, to, value);
        if (kind == Kind.Release)  return _canHandOver(token, Role.Entry, data, from, to, value);
        return false;
    }

    /// @inheritdoc IRoleHook
    function checkRoles(address token, RoleCheck[] calldata checks) public view virtual returns (bool) {
        for (uint256 i; i < checks.length; i++) {
            if (!checkRole(token, checks[i])) return false;
        }
        return true;
    }

    /// @dev Whether `to` answers to `role` for value from `from` on `token`: the one check a batch is made of.
    ///      Override to add a rule on the check's `assets`, `shares` and `effect`, such as a limit on `to`'s position.
    ///      A position that moves between two parties (`Effect.Moves`) is a transfer as well as whatever its role
    ///      says, so it also answers to `Role.Transfer`: a flavor that refuses transfers refuses a deposit request
    ///      handed to another account, and one that asks a member to take them asks one here.
    function checkRole(address token, RoleCheck calldata c) public view virtual returns (bool) {
        // A zero `from` names no source (see `IRoleHook`), so it has no hook data to read
        bytes16 fromData = c.from == address(0) ? bytes16(0) : IShareToken(token).hookDataOf(c.from);
        HookData memory data = HookData(fromData, IShareToken(token).hookDataOf(c.to));

        if (!_canHandOver(token, c.role, data, c.from, c.to, c.shares)) return false;
        return c.effect != Effect.Moves || c.role == Role.Transfer
            || _canHandOver(token, Role.Transfer, data, c.from, c.to, c.shares);
    }

    /// @inheritdoc IRoleHook
    /// @dev The reference hook limits no amount.
    function maxAllowed(address, RoleCheck[] calldata) external view virtual returns (uint256, uint256) {
        return (type(uint256).max, type(uint256).max);
    }

    /// @dev A hand-over of `value` shares: the source is not frozen and the destination answers to `role`. A
    ///      transfer's `value` is exact, a role check's is the check's `shares`, which may be an estimate (see
    ///      `RoleCheck`). Override and call `super` to add a rule between the two parties. A transfer and a role check
    ///      asking the same role reach it with the same arguments; a rule that binds only one of them goes in
    ///      `_decide` (a transfer, by its `Kind`) or `checkRole` (a role check) instead.
    function _canHandOver(
        address token,
        Role role,
        HookData memory data,
        address from,
        address to,
        uint256 /* value */
    )
        internal
        view
        virtual
        returns (bool)
    {
        return !_isFrozenAndNotExempt(token, data.from, from) && _qualifies(token, role, data.to, to);
    }

    /// @dev `user` is not frozen and `role` admits it, in this order: the role admits nobody, the role admits anyone,
    ///      `user` is a member (`_isMember`), `user` is an escrow (as in a transfer, so a fund-of-funds payout into
    ///      one passes), or the role takes or holds shares and `user` is a protocol contract (`_isProtocolContract`).
    ///      The roles that leave the pool refuse protocol contracts: a public relay would let anyone exit through
    ///      it. Override and call `super` to ask more of one party in a role.
    function _qualifies(address token, Role role, bytes16 data, address user) internal view virtual returns (bool) {
        if (_isFrozenAndNotExempt(token, data, user)) return false;

        Access admits = policy.access(role);
        if (admits == Access.Nobody) return false;
        if (admits == Access.Anyone) return true;
        if (_isMember(token, user, data)) return true;
        if (isEscrow(user)) return true;

        bool takesOrHoldsShares = role == Role.Entry || role == Role.Transfer;
        return takesOrHoldsShares && _isProtocolContract(user);
    }

    /// @dev Whether `user` is a member, from its hook data already read: the valid-until date has not passed.
    ///      Override to take membership from somewhere else, such as an identity registry; `isMember` follows it.
    function _isMember(
        address, /* token */
        address, /* user */
        bytes16 data
    )
        internal
        view
        virtual
        returns (bool)
    {
        return _validUntil(data) >= block.timestamp;
    }

    /// @dev A pool escrow or a Root-endorsed contract: protocol code that holds shares for an investor checked
    ///      elsewhere. `freeze` refuses one, `_qualifies` admits one to the roles that take or hold shares, and a
    ///      rule an extension adds between two holders can read it to leave them out. Override to add contracts of
    ///      a hook's own (a custom vault, say), calling `super`: they then count as endorsed ones do. It does not
    ///      make a freeze bit set before inert, which only an escrow's and the token's own vault's are.
    function _isProtocolContract(address addr) internal view virtual returns (bool) {
        return isEscrow(addr) || root.endorsed(addr);
    }

    /// @dev Whether `addr` is a centrifuge id written as an address, the receiver the registrar's `canBridge` checks a
    ///      cross-chain transfer against. Membership of that address is how a flavor that asks members to take
    ///      transfers admits a destination chain.
    function _isChainId(address addr) internal pure returns (bool) {
        return addr != address(0) && uint160(addr) <= type(uint16).max;
    }

    /// @dev Frozen, from hook data already read: the bit is ignored on an escrow and on a vault of `token`'s own
    ///      share class.
    function _isFrozenAndNotExempt(address token, bytes16 data, address user) internal view returns (bool) {
        return uint128(data).getBit(FREEZE_BIT) && !(isEscrow(user) || isShareClassVault(token, user));
    }

    //----------------------------------------------------------------------------------------------
    // Views
    //----------------------------------------------------------------------------------------------

    /// @inheritdoc IShareTokenHook
    function isEscrow(address addr) public view virtual returns (bool) {
        return !escrowProvider.poolId(addr).isNull();
    }

    /// @inheritdoc IShareTokenHook
    function isShareClassVault(address token, address addr) public view virtual returns (bool) {
        VaultDetails memory details = spokeRegistry.vaultDetails(addr);
        return details.isLinked && address(spokeRegistry.shareToken(details.poolId, details.scId)) == token;
    }

    /// @inheritdoc IShareTokenHook
    function access(Role role) external view virtual returns (Access) {
        return policy.access(role);
    }

    /// @inheritdoc IFreezable
    function isFrozen(address token, address user) external view virtual returns (bool) {
        return _getHookBit(token, user, FREEZE_BIT);
    }

    /// @inheritdoc IMemberlist
    function isMember(address token, address user) external view virtual returns (bool isValid, uint64 validUntil) {
        bytes16 data = IShareToken(token).hookDataOf(user);
        validUntil = _validUntil(data);
        isValid = _isMember(token, user, data);
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId) external pure virtual override returns (bool) {
        return interfaceId == type(ITransferHook).interfaceId || interfaceId == type(IRoleHook).interfaceId
            || interfaceId == type(IERC165).interfaceId;
    }

    //----------------------------------------------------------------------------------------------
    // Hook data
    //----------------------------------------------------------------------------------------------

    function _validUntil(bytes16 data) internal pure returns (uint64) {
        return uint64(uint128(data) >> VALID_UNTIL_OFFSET);
    }

    /// @dev `data` with its valid-until date replaced: the freeze flag and the flags a hook extension keeps in the
    ///      low bits stay as they are.
    function _withValidUntil(bytes16 data, uint64 validUntil) internal pure returns (bytes16) {
        uint128 flags = uint128(data) & type(uint64).max;
        return bytes16(flags | (uint128(validUntil) << VALID_UNTIL_OFFSET));
    }

    /// @dev Sets one flag of `user`'s hook data and keeps every other bit. Only bits 0 to 63 are reachable: the
    ///      valid-until bits above them belong to `updateMember`. An extension keeps its fields from
    ///      `FIRST_EXTENSION_BIT` up (see the layout above). The caller authorises the change and emits its own
    ///      event.
    function _setHookBit(address token, address user, uint8 bit, bool value) internal {
        require(bit < VALID_UNTIL_OFFSET, InvalidHookBit());

        uint128 hookData = uint128(IShareToken(token).hookDataOf(user));
        IShareToken(token).setHookData(user, bytes16(uint128(hookData.withBit(bit, value))));
    }

    /// @dev One flag of `user`'s hook data, from bit 0 (the freeze flag) to bit 63.
    function _getHookBit(address token, address user, uint8 bit) internal view returns (bool) {
        require(bit < VALID_UNTIL_OFFSET, InvalidHookBit());

        return uint128(IShareToken(token).hookDataOf(user)).getBit(bit);
    }
}
