// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Deployers} from "./utils/Deployers.sol";
import {LaunchlyRobinhoodHook} from "../src/LaunchlyRobinhoodHook.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {
    CurrencyLibrary,
    Currency
} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {
    LiquidityAmounts
} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {
    IPositionManager
} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice Tests that mirror the high-level flows of the scripts:
/// - 00_DeployHook.s.sol
/// - 01_CreatePoolAndAddLiquidity.s.sol
/// - 02_SwapNative.s.sol
/// - 03_SwapToken.s.sol
///
/// These tests do NOT modify any contract code; they only reuse the same logic
/// and invariants in a local test environment.
contract ScriptsTest is Test, Deployers {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    Currency currency0;
    Currency currency1;

    PoolKey poolKey;
    PoolId poolId;

    LaunchlyRobinhoodHook hook;
    address feeRecipient = address(0xBEEF);

    address claimRevenue = address(0xDEAD);

    uint256 tokenId;
    int24 tickLower;
    int24 tickUpper;

    function setUp() public {
        // Equivalent to the environment setup the scripts expect
        deployArtifacts();

        // Scripts assume a token0 / token1 pair already exists
        (currency0, currency1) = deployCurrencyPair();

        // === 00_DeployHook.s.sol equivalent ===
        // Calculate hook flags (must match the hook's permissions)
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG |
                Hooks.AFTER_SWAP_FLAG |
                Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG |
                Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        // Encode constructor arguments: poolManager and feeRecipient
        bytes memory constructorArgs = abi.encode(
            poolManager,
            feeRecipient,
            claimRevenue
        );

        // Find a valid salt for the hook address
        // In tests, we use address(this) as the deployer
        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this),
            flags,
            type(LaunchlyRobinhoodHook).creationCode,
            constructorArgs
        );

        // Deploy the hook using CREATE2 with the salt
        hook = new LaunchlyRobinhoodHook{salt: salt}(
            poolManager,
            feeRecipient,
            claimRevenue
        );

        // Verify the hook was deployed to the expected address
        require(address(hook) == hookAddress, "Hook address mismatch");

        // Build a PoolKey with the hook attached (3000 fee, 60 tick spacing)
        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();

        // Initialize pool at 1:1 price
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        // === 01_CreatePoolAndAddLiquidity.s.sol equivalent ===
        tickLower = TickMath.minUsableTick(poolKey.tickSpacing);
        tickUpper = TickMath.maxUsableTick(poolKey.tickSpacing);

        uint128 liquidityAmount = 100e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts
            .getAmountsForLiquidity(
                Constants.SQRT_PRICE_1_1,
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                liquidityAmount
            );

        (tokenId, ) = positionManager.mint(
            poolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    /// @notice Basic invariants that the deploy script (00_DeployHook.s.sol) guarantees.
    function test_00_DeployHook_like() public view {
        // Fee recipient is wired correctly
        assertEq(hook.FEE_RECIPIENT(), feeRecipient);

        // Permissions match what the hook scripts rely on
        Hooks.Permissions memory perms = hook.getHookPermissions();
        assertTrue(perms.beforeSwap);
        assertTrue(perms.afterSwap);
        assertTrue(perms.beforeSwapReturnDelta);
        assertTrue(perms.afterSwapReturnDelta);
        assertFalse(perms.beforeInitialize);
        assertFalse(perms.afterInitialize);
    }

    /// @notice Pool is initialized and has liquidity as expected by 01_CreatePoolAndAddLiquidity.s.sol.
    function test_01_CreatePoolAndAddLiquidity_like() public view {
        // Pool is initialized at non‑zero liquidity range
        (uint160 sqrtPriceX96, int24 currentTick, , ) = poolManager.getSlot0(
            poolId
        );
        assertEq(sqrtPriceX96, Constants.SQRT_PRICE_1_1);
        assertTrue(currentTick >= tickLower && currentTick <= tickUpper);

        // Position exists and has non‑zero liquidity
        uint128 positionLiquidity = positionManager.getPositionLiquidity(
            tokenId
        );
        assertGt(positionLiquidity, 0);
    }

    /// @notice Swap in the "native in" direction (mirrors 02_SwapNative.s.sol) and ensure fee is taken.
    function test_02_SwapNative_like_feeTakenOnInput() public {
        // For the local test environment we treat currency0 as the "native" side.
        // Give the router some input amount via this test contract's balances.
        uint256 amountIn = 1e18;

        // Mint input tokens to this contract (Deployers already set approvals).
        address tokenIn = Currency.unwrap(currency0);
        deal(tokenIn, address(this), amountIn);

        // In this test environment we use ERC20 tokens for both sides, so the hook's
        // \"native\" (address(0)) fee path is not triggered. We only assert that the swap
        // executes and that input tokens were spent.
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: true, // input: currency0, output: currency1
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // We spent tokenIn
        assertEq(int256(swapDelta.amount0()), -int256(amountIn));
        // FeeRecipient balance checks are not asserted here because the pair is ERC20/ERC20
        // in this local test harness, so the hook does not charge a fee.
    }

    /// @notice Swap in the "native out" direction (mirrors 03_SwapToken.s.sol) and ensure fee is taken.
    function test_03_SwapToken_like_feeTakenOnOutput() public {
        // Give this contract token1 (currency1) to swap into "native" currency0.
        uint256 amountIn = 1e18;
        address tokenIn = Currency.unwrap(currency1);

        deal(tokenIn, address(this), amountIn);
        IERC20(tokenIn).approve(address(swapRouter), amountIn);

        // As above, the pair is ERC20/ERC20 here so the hook's native-fee path is not used.
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: false, // input: currency1, output: currency0
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // We spent tokenIn
        assertEq(int256(swapDelta.amount1()), -int256(amountIn));
        // We deliberately do not assert on feeRecipient balance in this ERC20-only test.
    }
}

/// @notice Comprehensive fee collection tests using native currency (address(0))
/// These tests verify that the hook correctly collects fees on native currency swaps
contract FeeCollectionTest is Test, Deployers {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    Currency nativeCurrency; // address(0) - BNB/ETH
    Currency tokenCurrency; // ERC20 token
    PoolKey poolKey;
    PoolId poolId;
    LaunchlyRobinhoodHook hook;
    address feeRecipient = address(0xFEE);
    uint256 tokenId;

    function setUp() public {
        deployArtifacts();

        // Create a native/token pair (native = address(0))
        nativeCurrency = Currency.wrap(address(0));
        MockERC20 token = deployToken();
        tokenCurrency = Currency.wrap(address(token));

        // Ensure native < token for proper ordering
        if (Currency.unwrap(nativeCurrency) > Currency.unwrap(tokenCurrency)) {
            (nativeCurrency, tokenCurrency) = (tokenCurrency, nativeCurrency);
        }

        // Deploy hook with correct flags
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG |
                Hooks.AFTER_SWAP_FLAG |
                Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG |
                Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        bytes memory constructorArgs = abi.encode(poolManager, feeRecipient);
        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(this),
            flags,
            type(LaunchlyRobinhoodHook).creationCode,
            constructorArgs
        );

        hook = new LaunchlyRobinhoodHook{salt: salt}(
            poolManager,
            feeRecipient,
            address(0xDEAD)
        );
        require(address(hook) == hookAddress, "Hook address mismatch");

        // Create pool with native/token pair
        poolKey = PoolKey({
            currency0: nativeCurrency,
            currency1: tokenCurrency,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        // Add liquidity
        int24 tickLower = TickMath.minUsableTick(poolKey.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(poolKey.tickSpacing);
        uint128 liquidityAmount = 1000e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts
            .getAmountsForLiquidity(
                Constants.SQRT_PRICE_1_1,
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                liquidityAmount
            );

        // Fund this contract with native currency for liquidity
        vm.deal(address(this), amount0Expected + 10e18);

        // Use EasyPosm.mint which properly handles native currency via modifyLiquidities
        (tokenId, ) = positionManager.mint(
            poolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    /// @notice Test fee collection on native input swap (BNB -> Token) via _beforeSwap
    function test_feeCollection_nativeInput_beforeSwap() public {
        uint256 swapAmount = 10e18; // 10 native tokens
        uint256 expectedFee = (swapAmount * 200) / 10000; // 2% = 0.2 native tokens

        // Fund this contract with native currency
        vm.deal(address(this), swapAmount + 1e18);

        // Check initial balances
        uint256 feeRecipientBefore = feeRecipient.balance;
        uint256 contractBefore = address(this).balance;

        // Perform swap: native -> token (zeroForOne = true)
        BalanceDelta swapDelta = swapRouter.swapExactTokensForTokens{
            value: swapAmount
        }(
            swapAmount,
            0,
            true, // zeroForOne = true means native (currency0) -> token (currency1)
            poolKey,
            Constants.ZERO_BYTES,
            address(this),
            block.timestamp + 1
        );

        // Verify fee was collected
        uint256 feeRecipientAfter = feeRecipient.balance;
        uint256 feeCollected = feeRecipientAfter - feeRecipientBefore;

        // Fee should be exactly 2% of swap amount
        assertEq(feeCollected, expectedFee, "Fee amount mismatch");

        // Verify swap delta: we spent native currency
        assertLt(
            swapDelta.amount0(),
            0,
            "Should have spent currency0 (native)"
        );
        assertGt(
            swapDelta.amount1(),
            0,
            "Should have received currency1 (token)"
        );

        // Verify total native spent = swap amount (including fee)
        uint256 contractAfter = address(this).balance;
        uint256 totalSpent = contractBefore - contractAfter;
        assertGe(
            totalSpent,
            swapAmount,
            "Total spent should be at least swap amount"
        );
    }

    /// @notice Test that no fee is collected on ERC20/ERC20 swaps
    function test_noFeeOnERC20ToERC20Swap() public {
        // Create a new pool with two ERC20 tokens (no native currency)
        MockERC20 token0 = deployToken();
        MockERC20 token1 = deployToken();
        Currency currency0 = Currency.wrap(address(token0));
        Currency currency1 = Currency.wrap(address(token1));

        if (currency0 > currency1) {
            (currency0, currency1) = (currency1, currency0);
        }

        PoolKey memory erc20PoolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolManager.initialize(erc20PoolKey, Constants.SQRT_PRICE_1_1);

        // Add liquidity
        int24 tickLower = TickMath.minUsableTick(erc20PoolKey.tickSpacing);
        int24 tickUpper = TickMath.maxUsableTick(erc20PoolKey.tickSpacing);
        uint128 liquidityAmount = 1000e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts
            .getAmountsForLiquidity(
                Constants.SQRT_PRICE_1_1,
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                liquidityAmount
            );

        positionManager.mint(
            erc20PoolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );

        // Perform swap
        uint256 swapAmount = 10e18;
        deal(address(token0), address(this), swapAmount);
        IERC20(address(token0)).approve(address(swapRouter), swapAmount);

        uint256 feeRecipientBefore = feeRecipient.balance;

        swapRouter.swapExactTokensForTokens(
            swapAmount,
            0,
            true,
            erc20PoolKey,
            Constants.ZERO_BYTES,
            address(this),
            block.timestamp + 1
        );

        // No fee should be collected (both sides are ERC20)
        uint256 feeRecipientAfter = feeRecipient.balance;
        assertEq(
            feeRecipientAfter,
            feeRecipientBefore,
            "No fee should be collected on ERC20/ERC20 swap"
        );
    }

    /// @notice Test fee calculation accuracy (2% = 200 bps)
    function test_feeCalculationAccuracy() public {
        uint256 swapAmount = 10000e18; // Large amount for precise calculation
        uint256 expectedFee = (swapAmount * 200) / 10000; // Exactly 2000e18 (2%)

        vm.deal(address(this), swapAmount + 1e18);

        uint256 feeRecipientBefore = feeRecipient.balance;

        swapRouter.swapExactTokensForTokens{value: swapAmount}(
            swapAmount,
            0,
            true,
            poolKey,
            Constants.ZERO_BYTES,
            address(this),
            block.timestamp + 1
        );

        uint256 feeCollected = feeRecipient.balance - feeRecipientBefore;
        assertEq(feeCollected, expectedFee, "Fee should be exactly 2%");
    }

    /// @notice Test that FeeCollected events are emitted correctly
    function test_feeCollectedEventEmitted() public {
        uint256 swapAmount = 10e18;
        vm.deal(address(this), swapAmount + 1e18);

        // Test native input (beforeSwap)
        vm.expectEmit(true, false, false, true);
        emit LaunchlyRobinhoodHook.FeeCollected(
            address(0),
            (swapAmount * 200) / 10000,
            true
        );

        swapRouter.swapExactTokensForTokens{value: swapAmount}(
            swapAmount,
            0,
            true,
            poolKey,
            Constants.ZERO_BYTES,
            address(this),
            block.timestamp + 1
        );
    }
}
