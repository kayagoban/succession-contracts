// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title GasBurner — a hostile callee that burns its whole gas budget.
/// @notice Deployable twin of SerialWallet.t.sol's inline GasBurner: models a
///         callee that loops until it runs out of gas. The wallet's epilogue
///         reserve (EPILOGUE_RESERVE = 1,510) must survive the burn, so the
///         rotation stands and TransactionIsSuccess(false) is emitted.
contract GasBurner {
    fallback() external payable {
        burn();
    }

    receive() external payable {
        burn();
    }

    function burn() internal view {
        assembly ("memory-safe") {
            let g := gas()
            for {} gt(g, 200) { g := sub(g, 1) } {
                pop(g)
                g := sub(gas(), 1)
            }
            invalid()
        }
    }
}
