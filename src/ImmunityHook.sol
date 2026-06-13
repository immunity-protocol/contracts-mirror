// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

import {IMirror} from "./interfaces/IMirror.sol";

/// @title ImmunityHook
/// @notice Uniswap v4 BeforeSwap hook that consults a chain-local Mirror
///         and reverts if the swap router (`sender`), the originating
///         EOA (`tx.origin`), or either pool token is flagged.
///
///         Reverts carry the antibody ID so explorers and wallets can
///         deep-link to the antibody page that caused the block.
///
/// @dev    Single hook permission: BEFORE_SWAP (bit 7 = 0x0080). The
///         deployed contract address must encode this in its low 14 bits
///         — use HookMiner in the deploy script.
///
///         Hardening (SECURITY H-3 / M-1):
///           * Pausable (owner): when paused the hook fails OPEN — it stops
///             blocking and lets every swap through, so a bad Mirror feed can
///             never brick a pool. A safety hook must never become a DoS.
///           * Never-block allowlist (owner-set): addresses that are NEVER
///             reverted even if flagged — canonical routers, USDC, WETH, and
///             the protected set. Checked before reverting on
///             sender / tx.origin / token0 / token1.
contract ImmunityHook is BaseHook, Ownable, Pausable {
    IMirror public immutable mirror;

    /// @notice Addresses that are never reverted, even if flagged in the
    ///         Mirror. Belt-and-suspenders with the off-chain relayer's
    ///         protected-set filter; this is the on-chain guarantee that
    ///         flagging a blue-chip can't censor real trades.
    mapping(address => bool) public neverBlock;

    error SenderBlocked(address sender, bytes32 keccakId);
    error OriginBlocked(address origin, bytes32 keccakId);
    error TokenBlocked(address token, bytes32 keccakId);

    event NeverBlockSet(address indexed account, bool allowed);

    constructor(IPoolManager _poolManager, IMirror _mirror, address initialOwner)
        BaseHook(_poolManager)
        Ownable(initialOwner)
    {
        mirror = _mirror;
    }

    // ------------------------------------------------------------------
    //  Owner controls
    // ------------------------------------------------------------------

    /// @notice Pause the hook. While paused, `_beforeSwap` fails OPEN: it
    ///         performs no blocking checks so swaps always proceed.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Resume blocking checks.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Add/remove an address from the never-block allowlist.
    function setNeverBlock(address account, bool allowed) external onlyOwner {
        neverBlock[account] = allowed;
        emit NeverBlockSet(account, allowed);
    }

    /// @notice Batch variant of {setNeverBlock} for cheaper allowlist seeding.
    function setNeverBlockBatch(address[] calldata accounts, bool allowed) external onlyOwner {
        for (uint256 i = 0; i < accounts.length; i++) {
            neverBlock[accounts[i]] = allowed;
            emit NeverBlockSet(accounts[i], allowed);
        }
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        // Fail OPEN while paused: never block, never DoS the pool.
        if (paused()) return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        bytes32 id;
        if (!neverBlock[sender] && (id = mirror.isBlocked(sender)) != bytes32(0)) {
            revert SenderBlocked(sender, id);
        }
        if (!neverBlock[tx.origin] && (id = mirror.isBlocked(tx.origin)) != bytes32(0)) {
            revert OriginBlocked(tx.origin, id);
        }

        address t0 = Currency.unwrap(key.currency0);
        address t1 = Currency.unwrap(key.currency1);
        if (t0 != address(0) && !neverBlock[t0] && (id = mirror.isBlocked(t0)) != bytes32(0)) {
            revert TokenBlocked(t0, id);
        }
        if (t1 != address(0) && !neverBlock[t1] && (id = mirror.isBlocked(t1)) != bytes32(0)) {
            revert TokenBlocked(t1, id);
        }

        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }
}
