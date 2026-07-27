// SPDX-License-Identifier: MIT
// AUDIT FIX F-2026-14690: Lock pragma version to specific version instead of floating pragma
pragma solidity 0.8.28;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {IClaimRevenue} from "./interfaces/IClaimRevenue.sol";

contract LaunchlyRobinhoodHook is BaseHook, Ownable {
    uint256 public constant CREATOR_FEE_BPS = 6000; // 60% of 2% total fee = 1.2%
    uint256 public constant HOOK_FEE_BPS = 200; // 2% fee
    uint256 public constant FEE_DENOMINATOR = 10000;

    /// @notice Immutable fee recipient (set at deploy time, cannot be changed)
    address public immutable FEE_RECIPIENT;
    address public ClaimRevenueAddress;

    event FeeCollected(
        address indexed currency,
        uint256 amount,
        bool isBeforeSwap
    );

    constructor(
        IPoolManager _poolManager,
        address _feeRecipient,
        address _claimRevenue
    ) BaseHook(_poolManager) Ownable(_feeRecipient) {
        require(_feeRecipient != address(0), "fee recipient 0");
        // AUDIT FIX F-2026-14665: Optional validation to ensure recipient can accept native currency
        // Uncomment the line below to enforce EOA-only fee recipients
        require(_feeRecipient.code.length == 0, "recipient must be EOA");
        FEE_RECIPIENT = _feeRecipient;
        ClaimRevenueAddress = _claimRevenue;
    }

    // Reject direct deposits to avoid accidental ETH being stuck in the hook.
    receive() external payable {
        revert("no direct deposits");
    }
    fallback() external payable {
        revert("no fallback");
    }

    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return
            Hooks.Permissions({
                beforeInitialize: false,
                afterInitialize: false,
                beforeAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterAddLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true,
                afterSwap: true,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true,
                afterSwapReturnDelta: true,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            });
    }

    function _beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        // Determine if native currency is the input side for this swap.
        bool isNativeInput = params.zeroForOne
            ? (Currency.unwrap(key.currency0) == address(0))
            : (Currency.unwrap(key.currency1) == address(0));

        if (!isNativeInput) {
            return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
        }

        // AUDIT FIX F-2026-14661: Explicitly disallow exact-output swaps with clear error message
        require(
            params.amountSpecified < 0,
            "exact-output native-input not supported"
        );
        uint256 inputAmount = uint256(-params.amountSpecified);

        uint256 feeAmount = (inputAmount * HOOK_FEE_BPS) / FEE_DENOMINATOR;
        if (feeAmount == 0) {
            return (BaseHook.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
        }

        Currency nativeCurrency = params.zeroForOne
            ? key.currency0
            : key.currency1;
        Currency token = params.zeroForOne ? key.currency1 : key.currency0;

        // Take the fee (this will revert if not available).
        address tokenCreator = address(0);
        if (ClaimRevenueAddress != address(0)) {
            (tokenCreator, , , , ) = IClaimRevenue(ClaimRevenueAddress)
                .tokenConfigs(Currency.unwrap(token));
        }
        if (ClaimRevenueAddress == address(0) || tokenCreator == address(0)) {
            poolManager.take(nativeCurrency, FEE_RECIPIENT, feeAmount);
        } else {
            uint256 creatorAmount = (feeAmount * CREATOR_FEE_BPS) /
                FEE_DENOMINATOR; // 60% of total fee = 1.2%

            uint256 adminAmount = feeAmount - creatorAmount; // Remaining 0.8%

            poolManager.take(
                nativeCurrency,
                ClaimRevenueAddress,
                creatorAmount
            );
            _distribute(Currency.unwrap(token), creatorAmount, block.timestamp);
            poolManager.take(nativeCurrency, FEE_RECIPIENT, adminAmount);
        }
        // poolManager.take(nativeCurrency, config.secondary, secondaryAmount);
        emit FeeCollected(Currency.unwrap(nativeCurrency), feeAmount, true);

        // AUDIT FIX F-2026-14653: Use specified/unspecified semantics instead of currency0/currency1
        // For exact-input swaps, the specified currency is always the input token.
        // The fee is taken from the input (specified currency), so the delta must be applied
        // to the specified component, independent of pool token ordering.
        return (
            BaseHook.beforeSwap.selector,
            toBeforeSwapDelta(int128(int256(feeAmount)), 0),
            0
        );
    }

    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        bool isNativeOutput = !params.zeroForOne
            ? (Currency.unwrap(key.currency0) == address(0))
            : (Currency.unwrap(key.currency1) == address(0));

        if (!isNativeOutput) {
            return (BaseHook.afterSwap.selector, 0);
        }

        // AUDIT FIX F-2026-14654: Disallow exact-output swaps in afterSwap
        // The afterSwap return delta is always applied to the unspecified currency.
        // For exact-output swaps, the unspecified currency is the input, but the fee is taken
        // from the output, creating an accounting mismatch. Therefore, we only support exact-input.
        require(params.amountSpecified < 0, "exact-output not supported");

        int256 outputAmountSigned = !params.zeroForOne
            ? delta.amount0()
            : delta.amount1();
        if (outputAmountSigned <= 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        uint256 outputAmount = uint256(outputAmountSigned);
        uint256 feeAmount = (outputAmount * HOOK_FEE_BPS) / FEE_DENOMINATOR;
        if (feeAmount == 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        Currency nativeCurrency = !params.zeroForOne
            ? key.currency0
            : key.currency1;
        Currency token = params.zeroForOne ? key.currency0 : key.currency1;
        address tokenCreator = address(0);
        if (ClaimRevenueAddress != address(0)) {
            (tokenCreator, , , , ) = IClaimRevenue(ClaimRevenueAddress)
                .tokenConfigs(Currency.unwrap(token));
        }
        if (ClaimRevenueAddress == address(0) || tokenCreator == address(0)) {
            poolManager.take(nativeCurrency, FEE_RECIPIENT, feeAmount);
        } else {
            uint256 creatorAmount = (feeAmount * CREATOR_FEE_BPS) /
                FEE_DENOMINATOR; // 60% of total fee = 1.2%

            uint256 adminAmount = feeAmount - creatorAmount; // Remaining 0.8%

            poolManager.take(
                nativeCurrency,
                ClaimRevenueAddress,
                creatorAmount
            );
            _distribute(Currency.unwrap(token), creatorAmount, block.timestamp);
            poolManager.take(nativeCurrency, FEE_RECIPIENT, adminAmount);
        }
        emit FeeCollected(Currency.unwrap(nativeCurrency), feeAmount, false);

        return (BaseHook.afterSwap.selector, int128(int256(feeAmount)));
    }

    function _distribute(
        address token,
        uint256 amount,
        uint256 lastDistributionTimestamp
    ) internal {
        IClaimRevenue(ClaimRevenueAddress).distribute(
            token,
            amount,
            lastDistributionTimestamp
        );
    }

    function setClaimRevenue(address _claimRevenue) external onlyOwner {
        ClaimRevenueAddress = _claimRevenue;
    }
}
