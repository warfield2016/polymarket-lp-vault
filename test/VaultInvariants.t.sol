// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PolymarketLPVault} from "../contracts/Vault.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Makes random but valid calls, with an operator that trades, loses money and reports anything it likes.
contract VaultHandler is Test {
    PolymarketLPVault public vault;
    MockUSDC public usdc;
    address public operator;
    address[3] public users = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];

    uint256 public taken;
    uint256 public returned;

    constructor(PolymarketLPVault vault_, MockUSDC usdc_, address operator_) {
        vault = vault_;
        usdc = usdc_;
        operator = operator_;
    }

    function deposit(uint256 who, uint256 amount) external {
        address user = users[who % 3];
        amount = bound(amount, 100e6, 100_000e6);
        if (vault.maxDeposit(user) == 0 || vault.totalAssets() == 0 && vault.totalSupply() > 0) return;
        usdc.mint(user, amount);
        vm.startPrank(user);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, user);
        vm.stopPrank();
    }

    function queue(uint256 who, uint256 shares) external {
        address user = users[who % 3];
        uint256 balance = vault.balanceOf(user);
        if (balance == 0) return;
        vm.prank(user);
        vault.requestWithdrawal(bound(shares, 1, balance));
    }

    function claim(uint256 id) external {
        if (vault.nextWithdrawalId() == 0) return;
        id = id % vault.nextWithdrawalId();
        (address user, uint64 unlockAt, bool claimed,,) = vault.withdrawals(id);
        if (claimed) return;
        if (block.timestamp < unlockAt) vm.warp(unlockAt);
        vm.prank(user);
        try vault.claimWithdrawal(id) {}
        catch (bytes memory reason) {
            // Waiting for cash is the only acceptable reason to fail.
            assertEq(bytes4(reason), PolymarketLPVault.NotEnoughCash.selector);
        }
    }

    function fund(uint256 amount) external {
        uint256 limit = vault.fundingLimit();
        if (limit <= vault.operatorPrincipal()) return;
        amount = bound(amount, 1, limit - vault.operatorPrincipal());
        vm.prank(operator);
        vault.fundOperator(amount);
        taken += amount;
    }

    function giveBack(uint256 amount) external {
        amount = bound(amount, 1, 200_000e6);
        usdc.mint(operator, amount);
        vm.startPrank(operator);
        usdc.approve(address(vault), amount);
        vault.returnFunds(amount);
        vm.stopPrank();
        returned += amount;
    }

    function report(uint256 value) external {
        vm.prank(operator);
        vault.reportValue(bound(value, 0, 10_000_000e6));
    }

    function wait_(uint256 time) external {
        vm.warp(block.timestamp + bound(time, 1 minutes, 12 hours));
    }
}

contract VaultInvariants is Test {
    PolymarketLPVault internal vault;
    MockUSDC internal usdc;
    VaultHandler internal handler;
    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");

    function setUp() public {
        usdc = new MockUSDC();
        vault = new PolymarketLPVault(IERC20(address(usdc)), owner, operator, 1_500, 3_000, 24 hours);
        handler = new VaultHandler(vault, usdc, operator);
        targetContract(address(handler));
    }

    /// Collected fees are always covered by cash in the vault.
    function invariant_FeesAreCoveredByCash() public view {
        assertGe(usdc.balanceOf(address(vault)), vault.accruedFees());
    }

    /// The fee never exceeds its share of money that really came back, whatever the operator reports.
    function invariant_FeesComeOnlyFromReturnedMoney() public view {
        assertLe(vault.accruedFees(), handler.returned() * 1_500 / 10_000);
    }

    /// What the operator owes is never less than what it took minus what it returned.
    function invariant_PrincipalCoversWhatWasTaken() public view {
        assertGe(vault.operatorPrincipal() + handler.returned(), handler.taken());
    }

    /// After any history, if the operator disappears, every depositor can still get out.
    function afterInvariant() public {
        vm.warp(block.timestamp + 8 days);
        vault.openEmergencyExit();
        for (uint256 i; i < 3; i++) {
            address user = handler.users(i);
            uint256 shares = vault.balanceOf(user);
            if (shares == 0) continue;
            vm.prank(user);
            vault.requestWithdrawal(shares);
        }
        vm.warp(block.timestamp + 24 hours);
        for (uint256 id; id < vault.nextWithdrawalId(); id++) {
            (address user,, bool claimed,,) = vault.withdrawals(id);
            if (claimed) continue;
            vm.prank(user);
            vault.claimWithdrawal(id);
        }
        assertEq(vault.totalSupply(), 0);
        uint256 fees = vault.accruedFees();
        vm.prank(owner);
        vault.collectFees(owner);
        assertEq(usdc.balanceOf(owner), fees);
    }
}
