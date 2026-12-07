// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AccessManaged} from "@openzeppelin/contracts/access/manager/AccessManaged.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TemporaryFeeTypes as T} from "./TemporaryFeeTypes.sol";
import {TemporaryFeeMath} from "./TemporaryFeeMath.sol";

interface ITemporaryFeeOwner {
    function maxFee(PoolId id) external view returns (uint24);
}

/// @notice Per-Hook, non-upgradeable TempFee state. Holds no tokens or LP positions.
/// @dev Governance configures THIS component. Keeper permissions on the Hook do
/// not grant any rights here. Existing Hook policy and accounting stay in place.
contract TemporaryFeeController is AccessManaged {
    using PoolIdLibrary for PoolKey;
    using LPFeeLibrary for uint24;

    address public immutable hook;
    IPoolManager public immutable poolManager;
    TemporaryFeeMath public immutable feeMath;
    uint256 public constant MATH_GAS = 200_000;
    // Guarantee the math budget after EIP-150 and call overhead. An OOG during later writes
    // reverts the swap atomically, and preview performs no writes.
    uint256 public constant MIN_CALCULATION_GAS = MATH_GAS + MATH_GAS / 63 + 5_000;
    mapping(PoolId => T.Config) private configurations;
    mapping(PoolId => T.State) private states;

    error OnlyHook();
    error InvalidConfig();
    error InvalidPool();
    error InsufficientCalculationGas();
    error BlockNumberOverflow();
    event TemporaryFeeConfigSet(PoolId indexed poolId, T.Config config);
    event TemporaryFeeCalculationFailed(PoolId indexed poolId, uint64 blockNumber);

    constructor(IPoolManager manager, address authority_) AccessManaged(authority_) {
        hook = msg.sender;
        poolManager = manager;
        feeMath = new TemporaryFeeMath();
    }

    function setTemporaryFeeConfig(PoolKey calldata key, T.Config calldata c) external restricted {
        if (address(key.hooks) != hook || !key.fee.isDynamicFee()) revert InvalidPool();
        PoolId id = key.toId();
        uint24 cap = ITemporaryFeeOwner(hook).maxFee(id); // Also validates pool configuration.
        if (
            c.emaAlphaE6 == 0 || c.emaAlphaE6 > 1_000_000 || c.tempVolBetaE6 == 0 || c.tempVolBetaE6 > 1_000_000
                || c.tempThresholdPips == 0 || c.tempMaxThresholdPips < c.tempThresholdPips
                || c.tempCaptureE6 > 1_000_000 || c.tempCap > cap
        ) revert InvalidConfig();
        configurations[id] = c;
        delete states[id];
        emit TemporaryFeeConfigSet(id, c);
    }

    function configOf(PoolId id) external view returns (T.Config memory) {
        return configurations[id];
    }

    function stateOf(PoolId id) external view returns (T.State memory) {
        return states[id];
    }

    /// @dev Same ABI as the Hook callback, solely to forward calldata without a
    /// second encoder. PoolManager cannot call this component directly.
    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata) external {
        if (msg.sender != hook) revert OnlyHook();
        PoolId id = key.toId();
        T.Config memory c = configurations[id];
        if (!c.tempEnabled) return;
        uint64 blockNo = _blockNumber();
        T.State memory s = states[id];
        if (s.failed && s.blockNumber == blockNo) return;
        (uint160 price,,,) = StateLibrary.getSlot0(poolManager, id);
        (bool ok, T.State memory next,) = _calculate(c, s, price, params.zeroForOne, blockNo);
        if (ok) {
            states[id] = next;
        } else {
            // Preserve the last confirmed EMA/variance; do not adopt any candidate.
            states[id].failed = true;
            states[id].blockNumber = blockNo;
            emit TemporaryFeeCalculationFailed(id, blockNo);
        }
    }

    /// @notice Raw Temporary surcharge, before the pool's total cap.
    function temporaryFee(PoolId id, bool zeroForOne) public view returns (uint24) {
        T.Config memory c = configurations[id];
        if (!c.tempEnabled) return 0;
        uint64 blockNo = _blockNumber();
        T.State memory s = states[id];
        if (s.failed && s.blockNumber == blockNo) return 0;
        (uint160 price,,,) = StateLibrary.getSlot0(poolManager, id);
        (bool ok,, uint24 fee) = _calculate(c, s, price, zeroForOne, blockNo);
        return ok ? fee : 0;
    }

    /// @dev Hook supplies currentFee + raw MidBlock; add Temporary and apply one final cap.
    function preview(PoolId id, bool zeroForOne, uint256 base) external view returns (uint24) {
        uint256 fee = uint256(base) + temporaryFee(id, zeroForOne);
        uint24 cap = ITemporaryFeeOwner(hook).maxFee(id);
        return fee > cap ? cap : uint24(fee);
    }

    function _blockNumber() private view returns (uint64) {
        if (block.number > type(uint64).max) revert BlockNumberOverflow();
        return uint64(block.number);
    }

    function _calculate(T.Config memory c, T.State memory s, uint160 price, bool direction, uint64 blockNo)
        private
        view
        returns (bool ok, T.State memory next, uint24 fee)
    {
        bytes memory input = abi.encodeCall(TemporaryFeeMath.transition, (c, s, price, direction, blockNo));
        // An underfunded caller MUST revert, never buy a fee exemption by starving the math call.
        if (gasleft() < MIN_CALCULATION_GAS) revert InsufficientCalculationGas();
        address target = address(feeMath);
        bytes memory output = new bytes(416); // 12 State words + one fee word, all static.
        assembly ("memory-safe") {
            ok := staticcall(MATH_GAS, target, add(input, 32), mload(input), add(output, 32), 416)
            ok := and(ok, eq(returndatasize(), 416))
        }
        if (!ok || !_valid(output, c.tempCap, price, blockNo)) return (false, next, 0);
        (next, fee) = abi.decode(output, (T.State, uint24));
    }

    /// @dev Validate static ABI widths BEFORE abi.decode, so malformed output is
    /// a recoverable calculation failure rather than an uncaught decode revert.
    function _valid(bytes memory out, uint24 cap, uint160 price, uint64 blockNo) private pure returns (bool) {
        uint256[13] memory w;
        assembly ("memory-safe") { mcopy(w, add(out, 32), 416) }
        return (w[0] != 0 || w[1] != 0) && w[1] <= type(uint64).max && w[2] <= type(uint64).max
            && (w[3] != 0 || w[4] != 0) && w[4] <= type(uint64).max && w[5] <= type(uint64).max && w[6] == blockNo
            && w[7] == price && w[8] <= cap && w[9] <= 1 && w[10] <= 1 && w[11] == 0 && w[12] <= w[8];
    }
}
