// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LaunchlyRobinhoodHook} from "../src/LaunchlyRobinhoodHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {BaseScript} from "./base/BaseScript.sol";

contract DeployLaunchlyRobinhoodHookScript is BaseScript {
    // Fee recipient address - set this to your desired fee recipient
    address public constant FEE_RECIPIENT = 0xc8EC74b1C61049C9158C14c16259227e03E5B8EC;
    address public constant CLAIM_REVENUE = 0xa3535c5644d45F7983c8E649da0A789f461931c3;

    function run() external {
        // Calculate hook flags
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG |
            Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        // Encode constructor arguments: poolManager and feeRecipient
        bytes memory constructorArgs = abi.encode(poolManager, FEE_RECIPIENT, CLAIM_REVENUE);

        (address hookAddress, bytes32 salt) = HookMiner.find(
            address(0x4e59b44847b379578588920cA78FbF26c0B4956C),
            flags,
            type(LaunchlyRobinhoodHook).creationCode,
            constructorArgs
        );

        

        vm.startBroadcast();
        LaunchlyRobinhoodHook hook = new LaunchlyRobinhoodHook{salt: salt}(poolManager, FEE_RECIPIENT, CLAIM_REVENUE);
        vm.stopBroadcast();

        require(address(hook) == hookAddress, "Deploy LaunchlyRobinhoodHook Script: Hook Address Mismatch");

        
    }
}
