// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title PolymarketLPVault
 * @notice Depositors pool USDC. An operator may take a limited part of it to trade off-chain,
 *         returns it with any profit, and earns a fee on profit that has really come back.
 *
 * @dev Two numbers describe the money outside the vault, and they are never mixed up:
 *      - `operatorPrincipal` is a fact: USDC sent to the operator minus USDC returned.
 *        It sets the funding limit and decides what counts as profit.
 *      - `operatorValue` is a claim: what the operator says it holds now, cash and positions.
 *        It only affects the share price.
 *
 *      Unaudited and never deployed.
 */
contract PolymarketLPVault is ERC4626, Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2_500;
    uint16 public constant MAX_OPERATOR_FUNDING_BPS = 5_000;
    uint32 public constant MIN_WITHDRAWAL_DELAY = 6 hours;
    uint32 public constant MAX_WITHDRAWAL_DELAY = 7 days;
    /// @dev Deposits stop when the operator's last report is older than this.
    uint32 public constant MAX_REPORT_AGE = 4 hours;
    /// @dev Anyone can close the vault when the operator has been silent this long.
    uint32 public constant OPERATOR_TIMEOUT = 7 days;
    uint256 public constant MIN_DEPOSIT = 100e6;

    address public operator;
    uint16 public performanceFeeBps;
    uint16 public maxOperatorFundingBps;
    uint32 public withdrawalDelay;
    uint64 public lastReport;
    /// @notice Set once by `openEmergencyExit`. Deposits and operator funding stop for good.
    bool public closed;

    uint256 public operatorPrincipal;
    uint256 public operatorValue;
    /// @notice Fees on realised profit, held in the vault until the owner collects them.
    uint256 public accruedFees;

    struct Withdrawal {
        address user;
        uint64 unlockAt;
        bool claimed;
        uint256 shares;
        uint256 sharePrice; // when queued, scaled by 1e18
    }

    uint256 public nextWithdrawalId;
    mapping(uint256 => Withdrawal) public withdrawals;

    event OperatorSet(address indexed operator);
    event PerformanceFeeSet(uint16 bps);
    event MaxOperatorFundingSet(uint16 bps);
    event WithdrawalDelaySet(uint32 delay);
    event OperatorFunded(uint256 amount);
    event FundsReturned(uint256 amount, uint256 profit, uint256 fee);
    event ValueReported(uint256 value);
    event FeesCollected(address indexed to, uint256 amount);
    event WithdrawalQueued(
        uint256 indexed id, address indexed user, uint256 shares, uint256 sharePrice, uint64 unlockAt
    );
    event WithdrawalClaimed(uint256 indexed id, address indexed user, uint256 assets);
    event EmergencyExitOpened();

    error NotOperator();
    error NotYourWithdrawal();
    error ZeroShares();
    error DepositBelowMinimum();
    error WithdrawalNotReady();
    error WithdrawalAlreadyClaimed();
    error UseWithdrawalQueue();
    error FundingLimitExceeded();
    error NotEnoughCash();
    error OperatorStillActive();
    error VaultClosed();
    error OutOfBounds();

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    constructor(
        IERC20 usdc,
        address owner_,
        address operator_,
        uint16 feeBps,
        uint16 fundingBps,
        uint32 delay
    ) ERC20("Polymarket LP Vault", "pmLP") ERC4626(usdc) Ownable(owner_) {
        lastReport = uint64(block.timestamp);
        _setOperator(operator_);
        _setPerformanceFee(feeBps);
        _setMaxOperatorFunding(fundingBps);
        _setWithdrawalDelay(delay);
    }

    // ───────────────────────── Accounting ─────────────────────────

    /// @notice USDC in the vault that belongs to depositors. Collected fees are never paid out as withdrawals.
    function availableCash() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) - accruedFees;
    }

    /// @notice Cash plus what the operator reports, after the fee that its unrealised profit would cost.
    function totalAssets() public view override returns (uint256) {
        uint256 unrealised = _subOrZero(operatorValue, operatorPrincipal);
        return availableCash() + operatorValue - _fee(unrealised);
    }

    /// @notice Assets per share, scaled by 1e18.
    function sharePrice() public view returns (uint256) {
        return totalSupply() == 0 ? 1e18 : totalAssets().mulDiv(1e18, totalSupply());
    }

    /// @dev Rounds up, so the share price never counts on a fee smaller than the one charged later.
    function _fee(uint256 profit) internal view returns (uint256) {
        return profit.mulDiv(performanceFeeBps, 10_000, Math.Rounding.Ceil);
    }

    function _subOrZero(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    // ───────────────────────── Deposits ─────────────────────────

    /// @dev ERC-4626 requires these limits to match what the vault would really accept.
    function maxDeposit(address) public view override returns (uint256) {
        bool stale = block.timestamp - lastReport > MAX_REPORT_AGE;
        return paused() || closed || stale ? 0 : type(uint256).max;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        return maxDeposit(receiver);
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        nonReentrant
    {
        if (assets < MIN_DEPOSIT) revert DepositBelowMinimum();
        super._deposit(caller, receiver, assets, shares);
    }

    // ───────────────────────── Withdrawals ─────────────────────────

    /// @dev Instant withdrawals are off, because part of the money may be in open positions.
    function maxWithdraw(address) public pure override returns (uint256) {
        return 0;
    }

    function maxRedeem(address) public pure override returns (uint256) {
        return 0;
    }

    function _withdraw(address, address, address, uint256, uint256) internal pure override {
        revert UseWithdrawalQueue();
    }

    /// @notice Queue shares for withdrawal. The vault holds them until they are claimed.
    function requestWithdrawal(uint256 shares) external nonReentrant returns (uint256 id) {
        if (shares == 0) revert ZeroShares();
        uint256 price = sharePrice();
        uint64 unlockAt = uint64(block.timestamp + withdrawalDelay);
        _transfer(msg.sender, address(this), shares);
        id = nextWithdrawalId++;
        withdrawals[id] = Withdrawal(msg.sender, unlockAt, false, shares, price);
        emit WithdrawalQueued(id, msg.sender, shares, price, unlockAt);
    }

    /**
     * @notice Claim a queued withdrawal after the delay.
     * @dev Pays the lower of the queued and the current share price. Queued users give up later gains,
     *      and also share later losses, so nobody can leave a known loss to the people who stay.
     */
    function claimWithdrawal(uint256 id) external nonReentrant returns (uint256 assets) {
        Withdrawal storage w = withdrawals[id];
        if (w.user != msg.sender) revert NotYourWithdrawal();
        if (w.claimed) revert WithdrawalAlreadyClaimed();
        if (block.timestamp < w.unlockAt) revert WithdrawalNotReady();

        assets = w.shares.mulDiv(Math.min(w.sharePrice, sharePrice()), 1e18);
        if (assets > availableCash()) revert NotEnoughCash();

        w.claimed = true;
        _burn(address(this), w.shares);
        IERC20(asset()).safeTransfer(msg.sender, assets);
        emit WithdrawalClaimed(id, msg.sender, assets);
    }

    // ───────────────────────── Operator ─────────────────────────

    /// @notice The most the operator may hold. Uses only real money, never the operator's own report.
    function fundingLimit() public view returns (uint256) {
        return (availableCash() + operatorPrincipal).mulDiv(maxOperatorFundingBps, 10_000);
    }

    function fundOperator(uint256 amount) external onlyOperator whenNotPaused nonReentrant {
        if (closed) revert VaultClosed();
        if (operatorPrincipal + amount > fundingLimit()) revert FundingLimitExceeded();
        operatorPrincipal += amount;
        operatorValue += amount;
        IERC20(asset()).safeTransfer(operator, amount);
        emit OperatorFunded(amount);
    }

    /// @notice Return USDC to the vault. Only the part above what was taken counts as profit.
    function returnFunds(uint256 amount) external onlyOperator nonReentrant {
        uint256 profit = _subOrZero(amount, operatorPrincipal);
        uint256 fee = profit.mulDiv(performanceFeeBps, 10_000);
        operatorPrincipal = _subOrZero(operatorPrincipal, amount);
        operatorValue = _subOrZero(operatorValue, amount);
        accruedFees += fee;
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), amount);
        emit FundsReturned(amount, profit, fee);
    }

    /// @notice Report the value of everything the operator holds for the vault, cash included.
    function reportValue(uint256 value) external onlyOperator {
        if (closed) revert VaultClosed();
        operatorValue = value;
        lastReport = uint64(block.timestamp);
        emit ValueReported(value);
    }

    // ───────────────────────── Owner ─────────────────────────

    function collectFees(address to) external onlyOwner nonReentrant {
        uint256 amount = accruedFees;
        accruedFees = 0;
        IERC20(asset()).safeTransfer(to, amount);
        emit FeesCollected(to, amount);
    }

    /// @notice Stops deposits and operator funding. Withdrawals can never be paused.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function setOperator(address operator_) external onlyOwner {
        _setOperator(operator_);
    }

    function setPerformanceFee(uint16 bps) external onlyOwner {
        _setPerformanceFee(bps);
    }

    function setMaxOperatorFunding(uint16 bps) external onlyOwner {
        _setMaxOperatorFunding(bps);
    }

    function setWithdrawalDelay(uint32 delay) external onlyOwner {
        _setWithdrawalDelay(delay);
    }

    function _setOperator(address operator_) internal {
        operator = operator_;
        emit OperatorSet(operator_);
    }

    function _setPerformanceFee(uint16 bps) internal {
        if (bps > MAX_PERFORMANCE_FEE_BPS) revert OutOfBounds();
        performanceFeeBps = bps;
        emit PerformanceFeeSet(bps);
    }

    function _setMaxOperatorFunding(uint16 bps) internal {
        if (bps > MAX_OPERATOR_FUNDING_BPS) revert OutOfBounds();
        maxOperatorFundingBps = bps;
        emit MaxOperatorFundingSet(bps);
    }

    function _setWithdrawalDelay(uint32 delay) internal {
        if (delay < MIN_WITHDRAWAL_DELAY || delay > MAX_WITHDRAWAL_DELAY) revert OutOfBounds();
        withdrawalDelay = delay;
        emit WithdrawalDelaySet(delay);
    }

    // ───────────────────────── Emergency ─────────────────────────

    /**
     * @notice Anyone can close the vault when the operator has gone silent.
     * @dev Money held by the operator is valued at zero, so everyone shares the remaining cash equally.
     *      The operator can still return funds, and the share price rises if it does.
     */
    function openEmergencyExit() external {
        if (closed) revert VaultClosed();
        if (block.timestamp - lastReport <= OPERATOR_TIMEOUT) revert OperatorStillActive();
        closed = true;
        operatorValue = 0;
        emit EmergencyExitOpened();
    }
}
