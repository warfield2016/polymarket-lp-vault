// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PolymarketLPVault} from "../contracts/Vault.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

abstract contract VaultTestBase is Test {
    PolymarketLPVault internal vault;
    MockUSDC internal usdc;
    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint16 internal constant FEE = 1_500;
    uint16 internal constant FUNDING = 3_000;
    uint32 internal constant DELAY = 24 hours;

    function setUp() public virtual {
        usdc = new MockUSDC();
        vault = new PolymarketLPVault(IERC20(address(usdc)), owner, operator, FEE, FUNDING, DELAY);
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(vault), amount);
        shares = vault.deposit(amount, who);
        vm.stopPrank();
    }

    function _fund(uint256 amount) internal {
        vm.prank(operator);
        vault.fundOperator(amount);
    }

    function _report(uint256 value) internal {
        vm.prank(operator);
        vault.reportValue(value);
    }

    /// @dev Trading profit is simulated by minting whatever the operator lacks.
    function _return(uint256 amount) internal {
        uint256 held = usdc.balanceOf(operator);
        if (held < amount) usdc.mint(operator, amount - held);
        vm.startPrank(operator);
        usdc.approve(address(vault), amount);
        vault.returnFunds(amount);
        vm.stopPrank();
    }

    function _queueAll(address who) internal returns (uint256 id) {
        uint256 shares = vault.balanceOf(who);
        vm.prank(who);
        id = vault.requestWithdrawal(shares);
    }

    function _claim(address who, uint256 id) internal returns (uint256) {
        vm.prank(who);
        return vault.claimWithdrawal(id);
    }
}

contract VaultTest is VaultTestBase {
    // ───────────── Deposits ─────────────

    function test_FirstDepositMintsOneToOne() public {
        assertEq(_deposit(alice, 1_000e6), 1_000e6);
        assertEq(vault.totalAssets(), 1_000e6);
        assertEq(vault.sharePrice(), 1e18);
    }

    function test_LaterDepositorPaysTheCurrentPrice() public {
        _deposit(alice, 10_000e6);
        _fund(2_000e6);
        _return(4_000e6); // 2,000 profit, 300 fee: 11,700 for 10,000 shares
        uint256 shares = _deposit(bob, 11_700e6);
        assertApproxEqAbs(shares, 10_000e6, 10);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(alice)), 11_700e6, 10);
    }

    function test_DepositBelowMinimumReverts() public {
        usdc.mint(alice, 99e6);
        vm.startPrank(alice);
        usdc.approve(address(vault), 99e6);
        vm.expectRevert(PolymarketLPVault.DepositBelowMinimum.selector);
        vault.deposit(99e6, alice);
    }

    function test_NoDepositsWhenPaused() public {
        vm.prank(owner);
        vault.pause();
        _expectDepositsClosed();
        vm.prank(owner);
        vault.unpause();
        _deposit(alice, 100e6);
    }

    function test_NoDepositsWhenTheReportIsOld() public {
        vm.warp(block.timestamp + 4 hours);
        _deposit(alice, 100e6);
        vm.warp(block.timestamp + 1);
        _expectDepositsClosed();
        _report(0);
        _deposit(alice, 100e6);
    }

    function _expectDepositsClosed() internal {
        assertEq(vault.maxDeposit(bob), 0);
        assertEq(vault.maxMint(bob), 0);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, bob, 100e6, 0));
        vm.prank(bob);
        vault.deposit(100e6, bob);
    }

    // ───────────── Withdrawals ─────────────

    function test_InstantWithdrawalsAreOff() public {
        _deposit(alice, 1_000e6);
        assertEq(vault.maxWithdraw(alice), 0);
        assertEq(vault.maxRedeem(alice), 0);
        vm.startPrank(alice);
        vm.expectRevert();
        vault.withdraw(1_000e6, alice, alice);
        vm.expectRevert();
        vault.redeem(1_000e6, alice, alice);
        vm.expectRevert(PolymarketLPVault.UseWithdrawalQueue.selector);
        vault.withdraw(0, alice, alice);
    }

    function test_QueueThenClaim() public {
        _deposit(alice, 1_000e6);
        uint256 id = _queueAll(alice);
        assertEq(vault.balanceOf(address(vault)), 1_000e6);

        vm.expectRevert(PolymarketLPVault.WithdrawalNotReady.selector);
        _claim(alice, id);

        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(PolymarketLPVault.NotYourWithdrawal.selector);
        _claim(bob, id);

        assertEq(_claim(alice, id), 1_000e6);
        assertEq(usdc.balanceOf(alice), 1_000e6);
        assertEq(vault.totalSupply(), 0);

        vm.expectRevert(PolymarketLPVault.WithdrawalAlreadyClaimed.selector);
        _claim(alice, id);
    }

    function test_CannotQueueZeroOrMoreThanYouHold() public {
        uint256 shares = _deposit(alice, 1_000e6);
        vm.startPrank(alice);
        vm.expectRevert(PolymarketLPVault.ZeroShares.selector);
        vault.requestWithdrawal(0);
        vm.expectRevert();
        vault.requestWithdrawal(shares + 1);
    }

    function test_QueuedUsersGiveUpLaterGains() public {
        _deposit(alice, 10_000e6);
        _deposit(bob, 10_000e6);
        uint256 id = _queueAll(alice);
        _fund(1_000e6);
        _return(2_000e6);
        vm.warp(block.timestamp + DELAY);
        assertEq(_claim(alice, id), 10_000e6);
        assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(bob)), 10_850e6, 10);
    }

    function test_ClaimWaitsForCash() public {
        _deposit(alice, 10_000e6);
        _fund(3_000e6);
        uint256 id = _queueAll(alice);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(PolymarketLPVault.NotEnoughCash.selector);
        _claim(alice, id);
        _return(3_000e6);
        assertEq(_claim(alice, id), 10_000e6);
    }

    function test_WithdrawalsCannotBePaused() public {
        _deposit(alice, 1_000e6);
        vm.prank(owner);
        vault.pause();
        uint256 id = _queueAll(alice);
        vm.warp(block.timestamp + DELAY);
        assertEq(_claim(alice, id), 1_000e6);
    }

    // ───────────── Operator and fees ─────────────

    function test_FundingStopsAtTheLimit() public {
        _deposit(alice, 10_000e6);
        _fund(2_000e6);
        vm.expectRevert(PolymarketLPVault.FundingLimitExceeded.selector);
        _fund(1_000e6 + 1);
        _fund(1_000e6);
        assertEq(vault.operatorPrincipal(), 3_000e6);
        assertEq(vault.totalAssets(), 10_000e6);
    }

    function test_OnlyTheOperatorMovesOrReportsMoney() public {
        _deposit(alice, 10_000e6);
        vm.startPrank(alice);
        vm.expectRevert(PolymarketLPVault.NotOperator.selector);
        vault.fundOperator(1);
        vm.expectRevert(PolymarketLPVault.NotOperator.selector);
        vault.returnFunds(1);
        vm.expectRevert(PolymarketLPVault.NotOperator.selector);
        vault.reportValue(1);
    }

    function test_PauseStopsFunding() public {
        _deposit(alice, 10_000e6);
        vm.prank(owner);
        vault.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _fund(1);
    }

    function test_RealisedProfitPaysAFee() public {
        _deposit(alice, 10_000e6);
        _fund(2_000e6);
        _return(2_500e6);
        assertEq(vault.accruedFees(), 75e6);
        assertEq(vault.totalAssets(), 10_425e6);

        vm.prank(owner);
        vault.collectFees(bob);
        assertEq(usdc.balanceOf(bob), 75e6);
        assertEq(vault.accruedFees(), 0);
        assertEq(vault.totalAssets(), 10_425e6);
    }

    function test_LossesMustBeEarnedBackBeforeAFee() public {
        _deposit(alice, 10_000e6);
        _fund(2_000e6);
        _return(1_500e6); // 500 lost
        _report(0);
        assertEq(vault.totalAssets(), 9_500e6);

        _fund(1_000e6);
        _return(1_500e6); // 500 made back
        assertEq(vault.accruedFees(), 0);
        assertEq(vault.totalAssets(), 10_000e6);
    }

    function testFuzz_ReturningMoneyInPartsDoesNotMoveTheSharePrice(uint256 value, uint256 first) public {
        _deposit(alice, 10_000e6);
        _fund(3_000e6);
        value = bound(value, 1, 100_000e6);
        first = bound(first, 0, value);
        _report(value);
        uint256 before = vault.totalAssets();
        _return(first);
        assertApproxEqAbs(vault.totalAssets(), before, 2);
        _return(value - first);
        assertApproxEqAbs(vault.totalAssets(), before, 2);
    }

    // ───────────── Settings ─────────────

    function test_SettingsAreOwnerOnlyAndBounded() public {
        vm.startPrank(owner);
        vault.setPerformanceFee(2_500);
        vault.setMaxOperatorFunding(5_000);
        vault.setWithdrawalDelay(7 days);
        vault.setOperator(bob);
        assertEq(vault.operator(), bob);
        vm.expectRevert(PolymarketLPVault.OutOfBounds.selector);
        vault.setPerformanceFee(2_501);
        vm.expectRevert(PolymarketLPVault.OutOfBounds.selector);
        vault.setMaxOperatorFunding(5_001);
        vm.expectRevert(PolymarketLPVault.OutOfBounds.selector);
        vault.setWithdrawalDelay(7 days + 1);
        vm.expectRevert(PolymarketLPVault.OutOfBounds.selector);
        vault.setWithdrawalDelay(6 hours - 1);
        vm.stopPrank();

        vm.startPrank(alice);
        bytes memory denied = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.expectRevert(denied);
        vault.setPerformanceFee(0);
        vm.expectRevert(denied);
        vault.setMaxOperatorFunding(0);
        vm.expectRevert(denied);
        vault.setWithdrawalDelay(1 days);
        vm.expectRevert(denied);
        vault.setOperator(alice);
        vm.expectRevert(denied);
        vault.collectFees(alice);
        vm.expectRevert(denied);
        vault.pause();
    }

    // ───────────── Emergency exit ─────────────

    function test_EmergencyExitNeedsASilentOperator() public {
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(PolymarketLPVault.OperatorStillActive.selector);
        vault.openEmergencyExit();
        vm.warp(block.timestamp + 1);
        vault.openEmergencyExit();
        assertTrue(vault.closed());
    }

    function test_MoneyReturnedAfterClosingGoesToDepositorsWithoutAFee() public {
        _deposit(alice, 10_000e6);
        _fund(3_000e6);
        vm.warp(block.timestamp + 8 days);
        vault.openEmergencyExit();
        assertEq(vault.totalAssets(), 7_000e6);
        _return(3_000e6);
        assertEq(vault.totalAssets(), 10_000e6);
        assertEq(vault.accruedFees(), 0);
    }
}

/// @notice Each test reproduces a flaw found in an earlier version of the contract.
contract VaultRegressionTest is VaultTestBase {
    function setUp() public override {
        super.setUp();
        _deposit(alice, 10_000e6);
        _deposit(bob, 10_000e6);
    }

    /// The limit used to include the operator's own report, so a false one unlocked all the cash.
    function test_AFalseReportDoesNotRaiseTheFundingLimit() public {
        _report(1_000_000e6);
        assertEq(vault.fundingLimit(), 6_000e6);
        vm.expectRevert(PolymarketLPVault.FundingLimitExceeded.selector);
        _fund(6_000e6 + 1);
    }

    /// Positions used to be added on top of the cash that bought them.
    function test_BuyingPositionsIsNotAProfit() public {
        _fund(6_000e6);
        _report(6_000e6);
        assertEq(vault.totalAssets(), 20_000e6);
        assertEq(vault.accruedFees(), 0);
    }

    /// Fees used to be charged on reported gains and paid from depositors' cash.
    function test_AFalseReportDoesNotCreateAFee() public {
        _report(1_000_000e6);
        assertEq(vault.accruedFees(), 0);
    }

    /// The first to leave used to be paid in full, leaving the whole loss to everyone else.
    function test_QueuedUsersShareLaterLosses() public {
        _fund(6_000e6);
        uint256 a = _queueAll(alice);
        vm.warp(block.timestamp + 8 days);
        vault.openEmergencyExit();
        assertEq(_claim(alice, a), 7_000e6);

        uint256 b = _queueAll(bob);
        vm.warp(block.timestamp + DELAY);
        assertEq(_claim(bob, b), 7_000e6);
    }

    /// Deposits used to reopen after an emergency exit.
    function test_AClosedVaultStaysClosed() public {
        vm.warp(block.timestamp + 8 days);
        vault.openEmergencyExit();
        assertEq(vault.maxDeposit(alice), 0);
        vm.expectRevert(PolymarketLPVault.VaultClosed.selector);
        _report(0);
        vm.expectRevert(PolymarketLPVault.VaultClosed.selector);
        _fund(1);
        vm.expectRevert(PolymarketLPVault.VaultClosed.selector);
        vault.openEmergencyExit();
    }

    /// After 14 days a pause used to become permanent.
    function test_ALongPauseCanBeLifted() public {
        vm.prank(owner);
        vault.pause();
        vm.warp(block.timestamp + 30 days);
        vm.prank(owner);
        vault.unpause();
        _report(0);
        assertGt(vault.maxDeposit(alice), 0);
    }
}
