// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ERC20} from "../../../../src/misc/ERC20.sol";

import {IGroveBasinLike} from "../../../../src/vaults/liquidity/interfaces/IBasinLiquidityRoute.sol";

/// @dev Stands in for the Grove basin with a real token balance. What it advertises and what it can pay
///      are set separately, so the fuzzer can make a quote the venue then fails to honour. A payout lowers the
///      quote by what it paid, as a venue quoting its own liquidity does.
contract ERC20Basin is IGroveBasinLike {
    bytes32 public constant LIQUIDITY_PROVIDER_ROLE = keccak256("LIQUIDITY_PROVIDER_ROLE");

    ERC20 public immutable asset;
    uint256 public advertised;
    mapping(bytes32 => mapping(address => bool)) public hasRole;
    mapping(address provider => mapping(address asset => bool)) public lpAssetAllowed;

    constructor(ERC20 asset_, address liquidityProvider_) {
        asset = asset_;
        setLiquidityProvider(liquidityProvider_, true, true);
    }

    /// @dev The public basin's role model, for its one asset: any number of providers, and the asset allowed per
    ///      address, which a route needs to withdraw and no role.
    function setLiquidityProvider(address provider, bool isDepositor, bool allowed) public {
        hasRole[LIQUIDITY_PROVIDER_ROLE][provider] = isDepositor;
        lpAssetAllowed[provider][address(asset)] = allowed;
    }

    function advertise(uint256 amount) external {
        advertised = amount;
    }

    function previewWithdraw(address, uint256 max) external view returns (uint256, uint256) {
        uint256 assets = advertised < max ? advertised : max;
        return (assets, assets);
    }

    function withdraw(address asset_, address receiver, uint256 max) external returns (uint256 paid) {
        require(lpAssetAllowed[msg.sender][asset_], "withdraw not allowed");
        uint256 balance = asset.balanceOf(address(this));
        paid = balance < max ? balance : max;
        advertised -= paid < advertised ? paid : advertised;
        asset.transfer(receiver, paid);
    }
}
