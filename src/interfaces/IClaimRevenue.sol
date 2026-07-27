// SPDX-License-Identifier: MIT
// AUDIT FIX F-2026-14690: Lock pragma version to specific version instead of floating pragma
pragma solidity ^0.8.28;

interface IClaimRevenue {
    function distribute(
        address token,
        uint256 amount,
        uint256 lastDistributionTimestamp
    ) external;
    function setTokenConfig(
        address token,
        address creator,
        address bondingCurveAddress,
        address secondary,
        uint256 secondaryShare
    ) external;
    function tokenConfigs(address token) external view returns (
           address creator,
        address secondary, // set during
        uint256 secondaryShare,
        uint256 totalFee,
        uint256 lastDistributionTimestamp
    );
}