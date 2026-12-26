// A/B gas isolation: transact() with vs without ERC-1271 — one variable.
// Conclusion (traced to the end on an anvil fork of Sepolia):
// 1271 adds ~0 per-tx (22-gas A/B difference, and +198,721 at BIRTH only).
// The 300k-limit out-of-gas had NOTHING to do with 1271: the traced
// failing wrap (0x3333e07d, cast run on a fork) shows the inner
// WETH.deposit SUCCEEDING (111,994 gas, both events emitted) and the
// tx dying in the succession epilogue AFTER the deposit - the wrap
// shape simply needs >300k end-to-end (~340k+). The fix (estimate+30%
// at runtime, v0.2.31) covers it with ~110k margin, as measured. Two
// myths corrected in one night: "1271 dispatch tax" (falsified by this
// A/B) and "the wallet guards failed" (falsified by the trace; the
// live-estimate SpendCallFailed revert was an estimator-context
// artifact, not the on-chain truth).
pragma solidity ^0.8.24;
import {Test} from "../lib/forge-std/src/Test.sol";
import {WalletA} from "./WalletA1271Baseline.sol";
import {SerialWallet} from "../src/SerialWallet.sol";

contract GasABTest is Test {
    WalletA a;
    SerialWallet b;
    address king = makeAddr("king");
    address heir = makeAddr("heir");
    uint256 constant STIPEND = 0.001 ether;

    function setUp() public {
        vm.deal(address(this), 100 ether);
        a = new WalletA{value: 1 ether}(king, STIPEND);
        b = new SerialWallet{value: 1 ether}(king, STIPEND);
    }

    function test_transact_A_no1271() public {
        vm.prank(king);
        a.transact(address(0xdead), 0, "", heir);
    }

    function test_transact_B_with1271() public {
        vm.prank(king);
        b.transact(address(0xdead), 0, "", heir);
    }
}
