// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {Mirror} from "../src/Mirror.sol";
import {ImmunityHook} from "../src/ImmunityHook.sol";
import {IMirror} from "../src/interfaces/IMirror.sol";

interface IProtectedSet {
    function getAll() external view returns (address[] memory);
}

/// @notice One-shot Base Sepolia (84532) deploy: Mirror via CREATE2, the
///         mined ImmunityHook against the canonical v4 PoolManager, and the
///         never-block allowlist seeded from the live ProtectedSet plus the
///         canonical Uniswap v4 routers, USDC and WETH.
///
///         The broadcasting EOA is the Mirror admin + initial relayer and the
///         hook owner, so no extra authorize step is needed.
///
/// @dev    Broadcast with `--private-key`. Addresses below are the canonical
///         Base Sepolia Uniswap v4 deployments + the live Immunity contracts.
contract DeployBaseSepolia is Script {
    bytes32 internal constant MIRROR_SALT = keccak256("immunity.mirror.v1");

    // Canonical Uniswap v4 — Base Sepolia (chainId 84532).
    address internal constant POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;
    address internal constant UNIVERSAL_ROUTER = 0x492E6456D9528771018DeB9E87ef7750EF184104;
    address internal constant POSITION_MANAGER = 0x4B2C77d209D3405F41a037Ec6c77F7F5b8e2ca80;
    address internal constant POOL_SWAP_TEST = 0x8B5bcC363ddE2614281aD875bad385E0A785D3B9;

    // Live Immunity / token addresses on Base Sepolia.
    address internal constant PROTECTED_SET = 0x95faC80e27419619A9108C53573bf9A77967397A;
    address internal constant USDC = 0xe697EF7724453F239D8c0EB9295D87C344D9CE60;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    function run() external returns (Mirror mirror, ImmunityHook hook) {
        address deployer = msg.sender;

        vm.startBroadcast();

        // 1. Mirror — deployer is admin + initial relayer.
        mirror = new Mirror{salt: MIRROR_SALT}(deployer, deployer);

        // 2. Mine + deploy the hook (deployer = owner).
        uint160 flags = uint160(Hooks.BEFORE_SWAP_FLAG);
        bytes memory args = abi.encode(IPoolManager(POOL_MANAGER), IMirror(address(mirror)), deployer);
        (address expected, bytes32 hookSalt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(ImmunityHook).creationCode, args);
        hook = new ImmunityHook{salt: hookSalt}(IPoolManager(POOL_MANAGER), IMirror(address(mirror)), deployer);
        require(address(hook) == expected, "DeployBaseSepolia: hook address mismatch");

        // 3. Seed the never-block allowlist: canonical routers + USDC/WETH +
        //    the live protected set (belt-and-suspenders with the relayer).
        address[] memory protected = IProtectedSet(PROTECTED_SET).getAll();
        address[] memory allow = new address[](protected.length + 5);
        allow[0] = UNIVERSAL_ROUTER;
        allow[1] = POSITION_MANAGER;
        allow[2] = POOL_SWAP_TEST;
        allow[3] = USDC;
        allow[4] = WETH;
        for (uint256 i = 0; i < protected.length; i++) {
            allow[5 + i] = protected[i];
        }
        hook.setNeverBlockBatch(allow, true);

        vm.stopBroadcast();

        require(address(hook).code.length == 0 || uint160(address(hook)) & 0x3fff == flags, "flag bits");

        console2.log("chainId:        ", block.chainid);
        console2.log("deployer:       ", deployer);
        console2.log("Mirror:         ", address(mirror));
        console2.log("ImmunityHook:   ", address(hook));
        console2.log("PoolManager:    ", POOL_MANAGER);
        console2.log("hook flags(14): ", uint160(address(hook)) & 0x3fff);
        console2.log("allowlisted:    ", allow.length);
        for (uint256 i = 0; i < allow.length; i++) {
            console2.log("  -", allow[i]);
        }
    }
}
