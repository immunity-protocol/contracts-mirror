// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";

import {ImmunityHook} from "../src/ImmunityHook.sol";
import {IMirror} from "../src/interfaces/IMirror.sol";

/// @notice Fork integration test against the LIVE Base Sepolia deployment
///         (Mirror + seeded ImmunityHook + the 8 mirrored genesis targets).
///         Proves the four hardening guarantees end-to-end on real state:
///           (a) a swap whose sender/tx.origin is a flagged address reverts
///           (b) a normal swap succeeds
///           (c) an allowlisted/protected address succeeds even if flagged
///           (d) paused ⇒ no blocking (fails open)
///
/// @dev    Requires a Base Sepolia RPC. Skips gracefully when BASE_SEPOLIA_RPC_URL
///         is unset so the default `forge test` run never breaks.
contract ImmunityHookBaseSepoliaForkTest is Test {
    address internal constant POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;
    address internal constant MIRROR = 0x6C65b6588B6FE02D33fDc090E6F5432e3Df62fba;
    address payable internal constant HOOK = payable(0x42C8471FBDb1cC4B3DE774a890F98801f5F10080);
    address internal constant USDC = 0xe697EF7724453F239D8c0EB9295D87C344D9CE60;
    address internal constant UNIVERSAL_ROUTER = 0x492E6456D9528771018DeB9E87ef7750EF184104;

    // A flagged genesis target (mirrored by the seeder).
    address internal constant FLAGGED = 0x8589427373D6D84E98730D7795D8f6f8731FDA16;
    // A benign address that is not flagged.
    address internal constant CLEAN = address(0xC1EA11);
    // Benign pool tokens.
    address internal constant TOK_A = address(0x0000000000000000000000000000000000000B01);
    address internal constant TOK_B = address(0x0000000000000000000000000000000000000B02);

    ImmunityHook internal hook;
    IMirror internal mirror;
    bool internal active;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_SEPOLIA_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        active = true;
        hook = ImmunityHook(HOOK);
        mirror = IMirror(MIRROR);
    }

    function _key(address t0, address t1) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(HOOK)
        });
    }

    function _params() internal pure returns (SwapParams memory) {
        return SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: 4295128740});
    }

    function _swap(address sender, address t0, address t1) internal {
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(sender, _key(t0, t1), _params(), "");
    }

    function test_LiveStateSanity() public view {
        if (!active) return;
        assertTrue(mirror.isBlocked(FLAGGED) != bytes32(0), "genesis target must be mirrored");
        assertTrue(mirror.isBlocked(CLEAN) == bytes32(0), "clean addr must be clear");
        assertTrue(hook.neverBlock(USDC), "USDC must be allowlisted");
        assertTrue(hook.neverBlock(UNIVERSAL_ROUTER), "router must be allowlisted");
        assertFalse(hook.paused(), "hook should be live (unpaused)");
    }

    // (a) flagged sender / origin reverts
    function test_FlaggedSenderReverts() public {
        if (!active) return;
        bytes32 id = mirror.isBlocked(FLAGGED);
        vm.prank(POOL_MANAGER);
        vm.expectRevert(abi.encodeWithSelector(ImmunityHook.SenderBlocked.selector, FLAGGED, id));
        hook.beforeSwap(FLAGGED, _key(TOK_A, TOK_B), _params(), "");
    }

    function test_FlaggedOriginReverts() public {
        if (!active) return;
        bytes32 id = mirror.isBlocked(FLAGGED);
        vm.prank(POOL_MANAGER, FLAGGED);
        vm.expectRevert(abi.encodeWithSelector(ImmunityHook.OriginBlocked.selector, FLAGGED, id));
        hook.beforeSwap(CLEAN, _key(TOK_A, TOK_B), _params(), "");
    }

    // (b) normal swap succeeds
    function test_NormalSwapSucceeds() public {
        if (!active) return;
        _swap(CLEAN, TOK_A, TOK_B);
    }

    // (c) allowlisted/protected address succeeds even if (somehow) flagged
    function test_AllowlistedRouterBypassesEvenIfFlagged() public {
        if (!active) return;
        // Force-flag the router in the live Mirror via the relayer EOA, then
        // prove the allowlist still lets it through.
        bytes32 id = mirror.isBlocked(FLAGGED);
        vm.prank(0x18628A448938aD61C3AAd97Eca1f99DE310684B4);
        mirror.setAddressBlock(UNIVERSAL_ROUTER, id);
        assertTrue(mirror.isBlocked(UNIVERSAL_ROUTER) != bytes32(0), "router now flagged in mirror");
        // Allowlisted ⇒ no revert.
        _swap(UNIVERSAL_ROUTER, TOK_A, TOK_B);
    }

    function test_FlaggedTokenAllowlistedBypasses() public {
        if (!active) return;
        // USDC is allowlisted; even as a pool token it must not block.
        bytes32 id = mirror.isBlocked(FLAGGED);
        vm.prank(0x18628A448938aD61C3AAd97Eca1f99DE310684B4);
        mirror.setAddressBlock(USDC, id);
        _swap(CLEAN, USDC, TOK_B);
    }

    // (d) paused ⇒ fails open (no blocking)
    function test_PausedFailsOpen() public {
        if (!active) return;
        // Owner pauses; a normally-blocked sender now passes.
        vm.prank(hook.owner());
        hook.pause();
        _swap(FLAGGED, TOK_A, TOK_B);
        vm.prank(hook.owner());
        hook.unpause();
        // Sanity: blocking restored after unpause.
        bytes32 id = mirror.isBlocked(FLAGGED);
        vm.prank(POOL_MANAGER);
        vm.expectRevert(abi.encodeWithSelector(ImmunityHook.SenderBlocked.selector, FLAGGED, id));
        hook.beforeSwap(FLAGGED, _key(TOK_A, TOK_B), _params(), "");
    }
}
