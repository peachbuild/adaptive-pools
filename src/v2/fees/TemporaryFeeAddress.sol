// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TemporaryFeeController} from "./TemporaryFeeController.sol";

interface ITemporaryFeeHook {
    function temporaryFeeController() external view returns (TemporaryFeeController);
}

/// @notice Discover the immutable component through the V2 Hook's public getter.
/// @dev Callers still verify code, hook() and poolManager() before registration.
library TemporaryFeeAddress {
    function ofHook(address hook) internal view returns (TemporaryFeeController) {
        return ITemporaryFeeHook(hook).temporaryFeeController();
    }
}
