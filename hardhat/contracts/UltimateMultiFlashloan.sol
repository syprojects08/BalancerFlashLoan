// SPDX-License-Identifier: MIT
pragma solidity >=0.8.20;
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Address.sol";
import "./interfaces/IPool.sol";
import "./interfaces/IPancakePair.sol";
import "./interfaces/AggregatorV2V3Interface.sol";
import "./interfaces/IBalancerVault.sol";
import "./interfaces/IPancakeRouter02.sol";
import "./interfaces/ISwapRouter.sol";

contract UltimateMultiFlashloanContract is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;
    using Address for address;

    address public constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address public constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;

    address[10] public admins;
    mapping(address => uint256) public adminSlots;

    struct UserSubscription {
        uint128 expiry;
        uint128 totalPaid;
    }

    mapping(address => UserSubscription) public userSubscriptions;

    uint256 public weeklyPriceUSD = 20 * 1e18;
    uint256 public monthlyPriceUSD = 50 * 1e18;
    uint256 public yearlyPriceUSD = 500 * 1e18;

    address public bnbUsdPriceFeed;
    address public aavePoolAddress;
    address public balancerVaultAddress;

    bool public paused;

    struct BatchSwapParams {
        address[] tokens;
        uint256[] amounts;
        uint256 minOutputAmount;
        bytes[] swapData;
    }

    error Unauthorized();
    error SubscriptionExpired();
    error ExecutionFailed();
    error InvalidPayment();
    error InvalidAdminIndex();
    error ArbitrageNoProfit();
    error InvalidPath();
    error UnsupportedProvider();
    error EnforcedPause();
    error ZeroAddress();
    error ArrayLengthMismatch();

    event ArbitrageExecuted(address indexed user, uint256 profitAmount, uint256 repaymentFee);
    event SubscriptionUpdated(address indexed user, uint256 expiryTimestamp, uint256 amountPaid);
    event AdminUpdated(uint256 indexed idx, address indexed oldAdmin, address indexed newAdmin);
    event EmergencyPauseToggled(bool paused, address indexed triggeredBy);
    event BatchSwapExecuted(address indexed caller, uint256 profit, address[] tokens, uint256[] amounts);

    modifier onlyAdmin1To5() {
        if ((msg.sender != owner() && adminSlots[msg.sender] < 1) || adminSlots[msg.sender] > 5) revert Unauthorized();
        _;
    }

    modifier canExecute() {
        if (paused) revert EnforcedPause();
        if (msg.sender != owner() && adminSlots[msg.sender] == 0 && userSubscriptions[msg.sender].expiry <= block.timestamp)
            revert SubscriptionExpired();
        _;
    }

    constructor() Ownable(msg.sender) {}

    receive() external payable {}

    // ========== Flashloan Arbitrage Functions ==========
    function startArbitrage(
        uint8 providerId,
        address targetPool,
        address assetToken,
        uint256 borrowAmount,
        bytes calldata routerPayload
    ) external canExecute nonReentrant {
        if (assetToken == address(0) || targetPool == address(0) || borrowAmount == 0) revert ZeroAddress();

        if (providerId == 1) {
            IAavePool(targetPool).flashLoanSimple(address(this), assetToken, borrowAmount, routerPayload, 0);
        } else if (providerId == 2) {
            address[] memory tokens = new address[](1);
            tokens[0] = assetToken;
            uint256[] memory amounts = new uint256[](1);
            amounts[0] = borrowAmount;
            IBalancerVault(targetPool).flashLoan(address(this), tokens, amounts, abi.encode(address(this), routerPayload));
        } else if (providerId == 3) {
            address token0 = IPancakePair(targetPool).token0();
            uint256 amount0Out = (assetToken == token0) ? borrowAmount : 0;
            uint256 amount1Out = (assetToken == token0) ? 0 : borrowAmount;
            uint256 expectedFee = (borrowAmount * 25) / 10000;
            if (expectedFee == 0) expectedFee = 1;
            IPancakePair(targetPool).swap(amount0Out, amount1Out, address(this), abi.encode(assetToken, borrowAmount, expectedFee, routerPayload));
        } else {
            revert UnsupportedProvider();
        }
    }

    function executeOperation(
        address asset,
        uint256 amount,
        uint256 fee,
        address initiator,
        bytes calldata params
    ) external returns (bool) {
        if (initiator != address(this) || asset == address(0)) revert Unauthorized();
        uint256 totalOwed = amount + fee;
        _executeArbitrageRouter(asset, amount, params);
        if (IERC20(asset).balanceOf(address(this)) < totalOwed) revert ArbitrageNoProfit();
        IERC20(asset).forceApprove(msg.sender, totalOwed);
        emit ArbitrageExecuted(initiator, IERC20(asset).balanceOf(address(this)) - totalOwed, fee);
        return true;
    }

    function pancakeCall(
        address sender,
        uint256,
        uint256,
        bytes calldata data
    ) external {
        if (sender != address(this)) revert Unauthorized();
        (address tokenBorrowed, uint256 amountBorrowed, uint256 feeOwed, bytes memory routerPayload) = abi.decode(data, (address, uint256, uint256, bytes));
        uint256 totalOwed = amountBorrowed + feeOwed;
        _executeArbitrageRouter(tokenBorrowed, amountBorrowed, routerPayload);
        if (IERC20(tokenBorrowed).balanceOf(address(this)) < totalOwed) revert ArbitrageNoProfit();
        IERC20(tokenBorrowed).safeTransfer(msg.sender, totalOwed);
    }

    function receiveFlashLoan(
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata feeAmounts,
        bytes calldata userData
    ) external {
        if (tokens.length != amounts.length || tokens.length != feeAmounts.length) revert ArrayLengthMismatch();
        (address initiator, bytes memory routerPayload) = abi.decode(userData, (address, bytes));
        if (initiator != address(this)) revert Unauthorized();
        address targetAsset = tokens[0];
        uint256 amountBorrowed = amounts[0];
        uint256 feeOwed = feeAmounts[0];
        uint256 totalOwed = amountBorrowed + feeOwed;
        _executeArbitrageRouter(targetAsset, amountBorrowed, routerPayload);
        if (IERC20(targetAsset).balanceOf(address(this)) < totalOwed) revert ArbitrageNoProfit();
        IERC20(targetAsset).safeTransfer(msg.sender, totalOwed);
        emit ArbitrageExecuted(initiator, IERC20(targetAsset).balanceOf(address(this)) - totalOwed, feeOwed);
    }

    function uniswapV3FlashCallback(
        uint256 fee0,
        uint256 fee1,
        bytes calldata data
    ) external {
        (address token0, address token1, uint256 amount0, uint256 amount1, address initiator, bytes memory routerPayload) = abi.decode(data, (address, address, uint256, uint256, address, bytes));
        if (initiator != address(this)) revert Unauthorized();
        if (amount0 > 0) {
            uint256 totalOwed0 = amount0 + fee0;
            _executeArbitrageRouter(token0, amount0, routerPayload);
            if (IERC20(token0).balanceOf(address(this)) < totalOwed0) revert ArbitrageNoProfit();
            IERC20(token0).safeTransfer(msg.sender, totalOwed0);
        } else {
            uint256 totalOwed1 = amount1 + fee1;
            _executeArbitrageRouter(token1, amount1, routerPayload);
            if (IERC20(token1).balanceOf(address(this)) < totalOwed1) revert ArbitrageNoProfit();
            IERC20(token1).safeTransfer(msg.sender, totalOwed1);
        }
    }

    // ========== EIP-7702 Batch Swap Functions ==========
    function executeBatchSwap(
        BatchSwapParams calldata swapParams,
        uint8 providerId,
        address targetRouter
    ) external canExecute nonReentrant {
        if (swapParams.tokens.length != swapParams.amounts.length || swapParams.tokens.length != swapParams.swapData.length || targetRouter == address(0))
            revert ArrayLengthMismatch();

        uint256 totalInputAmount;
        for (uint256 i = 0; i < swapParams.tokens.length; i++) {
            if (swapParams.tokens[i] == address(0) || swapParams.amounts[i] == 0) revert ZeroAddress();
            totalInputAmount += swapParams.amounts[i];
            IERC20(swapParams.tokens[i]).safeTransferFrom(msg.sender, address(this), swapParams.amounts[i]);
            IERC20(swapParams.tokens[i]).forceApprove(targetRouter, swapParams.amounts[i]);
        }

        uint256[] memory outputAmounts;
        if (providerId == 2) {
            outputAmounts = _executePancakeBatchSwap(swapParams, targetRouter);
        } else if (providerId == 3) {
            outputAmounts = _executeUniswapV3BatchSwap(swapParams, targetRouter);
        } else {
            revert UnsupportedProvider();
        }

        uint256 totalOutputAmount;
        for (uint256 i = 0; i < outputAmounts.length; i++) {
            totalOutputAmount += outputAmounts[i];
        }

        if (totalOutputAmount < swapParams.minOutputAmount) revert ArbitrageNoProfit();

        for (uint256 i = 0; i < swapParams.tokens.length; i++) {
            IERC20(swapParams.tokens[i]).safeTransfer(msg.sender, outputAmounts[i]);
        }

        emit BatchSwapExecuted(msg.sender, totalOutputAmount - totalInputAmount, swapParams.tokens, outputAmounts);
    }

    function _executePancakeBatchSwap(
        BatchSwapParams memory swapParams,
        address targetRouter
    ) private returns (uint256[] memory) {
        uint256[] memory outputAmounts = new uint256[](swapParams.tokens.length);
        uint256 executionDeadline = block.timestamp + 300;

        for (uint256 i = 0; i < swapParams.tokens.length; i++) {
            address[] memory path = new address[](2);
            path[0] = swapParams.tokens[i];
            path[1] = swapParams.tokens[(i + 1) % swapParams.tokens.length];
            uint256 minOutput = (swapParams.amounts[i] * 95) / 100;
            outputAmounts[i] = IPancakeRouter02(targetRouter).getAmountsOut(swapParams.amounts[i], path)[path.length - 1];
            if (outputAmounts[i] < minOutput) revert ArbitrageNoProfit();
            IPancakeRouter02(targetRouter).swapExactTokensForTokens(swapParams.amounts[i], minOutput, path, address(this), executionDeadline);
        }

        return outputAmounts;
    }

    function _executeUniswapV3BatchSwap(
        BatchSwapParams memory swapParams,
        address targetRouter
    ) private returns (uint256[] memory) {
        uint256[] memory outputAmounts = new uint256[](swapParams.tokens.length);
        uint256 executionDeadline = block.timestamp + 300;

        for (uint256 i = 0; i < swapParams.tokens.length; i++) {
            ISwapRouter.ExactInputParams memory params = ISwapRouter.ExactInputParams({
                path: swapParams.swapData[i],
                recipient: address(this),
                deadline: executionDeadline,
                amountIn: swapParams.amounts[i],
                amountOutMinimum: (swapParams.amounts[i] * 95) / 100
            });
            outputAmounts[i] = ISwapRouter(targetRouter).exactInput(params);
        }

        return outputAmounts;
    }

    // ========== Subscription Functions ==========
    function subscribeWithToken(uint8 tier) external nonReentrant {
        if (paused) revert EnforcedPause();
        uint256 usdAmount = _getTierPrice(tier);
        IERC20(USDT).safeTransferFrom(msg.sender, address(this), usdAmount);
        _processSubscriptionExtension(msg.sender, tier, usdAmount);
    }

    function subscribeWithBNB(uint8 tier) external payable nonReentrant {
        if (paused) revert EnforcedPause();
        uint256 usdAmount = _getTierPrice(tier);
        uint256 requiredBNB = getBNBConversionAmount(usdAmount);
        if (msg.value < requiredBNB) revert InvalidPayment();
        _processSubscriptionExtension(msg.sender, tier, usdAmount);
        uint256 excessRefund = msg.value - requiredBNB;
        if (excessRefund > 0) {
            (bool success, ) = payable(msg.sender).call{value: excessRefund}("");
            if (!success) revert ExecutionFailed();
        }
    }

    function getBNBConversionAmount(uint256 usdAmountInWei) public view returns (uint256) {
        (, int256 price, , uint256 updatedAt, ) = AggregatorV2V3Interface(bnbUsdPriceFeed).latestRoundData();
        if (price <= 0 || block.timestamp - updatedAt > 3600) revert ExecutionFailed();
        return (usdAmountInWei * 1e18) / (uint256(price) * 1e10);
    }

    function _getTierPrice(uint8 tier) private view returns (uint256) {
        if (tier == 1) return weeklyPriceUSD;
        if (tier == 2) return monthlyPriceUSD;
        if (tier == 3) return yearlyPriceUSD;
        revert InvalidPayment();
    }

    function _processSubscriptionExtension(address user, uint8 tier, uint256 usdAmount) private {
        uint256 addedDays = tier == 1 ? 7 : tier == 2 ? 30 : 365;
        uint256 currentExpiry = userSubscriptions[user].expiry;
        uint256 newExpiry = currentExpiry > block.timestamp ? currentExpiry + (addedDays * 1 days) : block.timestamp + (addedDays * 1 days);
        userSubscriptions[user].expiry = uint128(newExpiry);
        userSubscriptions[user].totalPaid += uint128(usdAmount);
        emit SubscriptionUpdated(user, newExpiry, usdAmount);
    }

    // ========== Admin Functions ==========
    function setPaused(bool _paused) external onlyAdmin1To5 {
        paused = _paused;
        emit EmergencyPauseToggled(_paused, msg.sender);
    }

    function setAdmin(uint256 idx, address newAdmin) external onlyOwner {
        if (idx >= 10) revert InvalidAdminIndex();
        address oldAdmin = admins[idx];
        if (oldAdmin != address(0)) adminSlots[oldAdmin] = 0;
        admins[idx] = newAdmin;
        if (newAdmin != address(0)) adminSlots[newAdmin] = idx + 1;
        emit AdminUpdated(idx, oldAdmin, newAdmin);
    }

    function updatePoolAddresses(address _aavePool, address _balancerVault) external onlyAdmin1To5 {
        aavePoolAddress = _aavePool;
        balancerVaultAddress = _balancerVault;
    }

    function withdrawSubscriptionFees(address token, address recipient) external onlyOwner {
        if (recipient == address(0)) revert InvalidPayment();
        if (token == address(0)) {
            (bool success, ) = payable(recipient).call{value: address(this).balance}("");
            if (!success) revert ExecutionFailed();
        } else {
            IERC20(token).safeTransfer(recipient, IERC20(token).balanceOf(address(this)));
        }
    }

    function setPriceFeedRegistry(address _newFeed) external onlyAdmin1To5 {
        if (_newFeed == address(0)) revert ZeroAddress();
        bnbUsdPriceFeed = _newFeed;
    }

    // ========== Arbitrage Router ==========
    function _executeArbitrageRouter(
        address assetBorrowed,
        uint256 amountBorrowed,
        bytes memory pathParams
    ) private {
        (uint8 poolType, address targetRouter, uint256 minProfitMargin, bytes memory encodedPath) = abi.decode(pathParams, (uint8, address, uint256, bytes));
        if (targetRouter == address(0)) revert ZeroAddress();
        uint256 executionDeadline = block.timestamp + 120;
        address[] memory path = abi.decode(encodedPath, (address[]));
        if (path.length == 0 || path[0] != assetBorrowed) revert InvalidPath();

        IERC20(assetBorrowed).forceApprove(targetRouter, amountBorrowed);
        minProfitMargin = (amountBorrowed * 990) / 1000;

        if (poolType == 2) {
            IPancakeRouter02(targetRouter).swapExactTokensForTokensSupportingFeeOnTransferTokens(amountBorrowed, minProfitMargin, path, address(this), executionDeadline);
        } else if (poolType == 3) {
            ISwapRouter(targetRouter).exactInput(ISwapRouter.ExactInputParams({path: encodedPath, recipient: address(this), deadline: executionDeadline, amountIn: amountBorrowed, amountOutMinimum: minProfitMargin}));
        } else {
            revert UnsupportedProvider();
        }
    }
}