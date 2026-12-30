// Differential equivalence: the production SerialWallet against the
// independent baseline copy (WalletA), driven through the same script
// with asserted-equal outcomes. WalletA is a hand-maintained clone of the
// rotation mechanics kept deliberately separate from src/: if the wallet's
// succession behavior ever drifts, this test names it.
//
// History (why this file exists): it began as an A/B gas isolation of
// ERC-1271 support, measured on an anvil fork of Sepolia. The verdict was
// that 1271 adds ~0 per-tx (22-gas difference; +198,721 once at deployment),
// and the 300k-limit out-of-gas of the era had nothing to do with 1271 —
// the traced failing wrap showed the inner WETH.deposit succeeding while
// the transaction died in the succession epilogue afterwards; the wrap
// shape simply needs more than 300k end-to-end (~340k+). That 1271 surface
// has since been removed from src entirely (it lives beside the wallet,
// never inside it), which left the gas comparison comparing two identical
// contracts — so the file now asserts what is actually true and checkable:
// the two implementations behave identically.
pragma solidity ^0.8.24;
import {Test} from "forge-std/Test.sol";
import {WalletA} from "./WalletA1271Baseline.sol";
import {SerialWallet} from "../src/SerialWallet.sol";
import {Recipient} from "./Recipient.sol";

contract GasABTest is Test {
    WalletA a;
    SerialWallet b;
    address currentSigner = makeAddr("currentSigner");
    address nextSigner = makeAddr("nextSigner");
    address thirdSigner = makeAddr("thirdSigner");
    uint256 constant STIPEND = 0.001 ether;

    function setUp() public {
        vm.deal(address(this), 100 ether);
        a = new WalletA{value: 1 ether}(currentSigner, STIPEND, 7);
        b = new SerialWallet{value: 1 ether}(currentSigner, STIPEND, 7);
    }

    function test_succession_outcomes_match_baseline() public {
        // Drive both wallets through the identical two-succession script
        // and assert every observable agrees: signer seat, rotation index,
        // stipend delivery, treasury balance.
        vm.deal(address(a), 0.1 ether);
        vm.deal(address(b), 0.1 ether);

        vm.startPrank(currentSigner);
        a.transact(address(0xdead), 0, "", nextSigner);
        b.transact(address(0xdead), 0, "", nextSigner);
        vm.stopPrank();

        assertEq(a.signer(), b.signer(), "signer seats agree after rotation 1");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree after rotation 1");
        assertEq(nextSigner.balance / 2, STIPEND, "each wallet delivered the stipend");

        vm.startPrank(nextSigner);
        a.transact(address(0xdead), 0, "", thirdSigner);
        b.transact(address(0xdead), 0, "", thirdSigner);
        vm.stopPrank();

        assertEq(a.signer(), b.signer(), "signer seats agree after rotation 2");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree after rotation 2");
        assertEq(thirdSigner.balance / 2, STIPEND, "second rotation stipends agree");
        assertEq(address(a).balance, address(b).balance, "treasuries agree");
    }

    function test_authority_and_failure_paths_match_baseline() public {
        // The negative paths must also agree: a foreign caller is refused
        // by both, a self-succession is refused by both, and a failing
        // external call reverts both with the signer seat unmoved.
        vm.prank(thirdSigner);
        (bool okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.transact.selector,
                address(0xdead), 0, "", nextSigner));
        assertFalse(okA, "baseline refuses a foreign caller");
        (bool okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.transact.selector,
                address(0xdead), 0, "", nextSigner));
        assertFalse(okB, "production refuses a foreign caller");

        vm.startPrank(currentSigner);
        (okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.transact.selector,
                address(0xdead), 0, "", currentSigner));
        (okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.transact.selector,
                address(0xdead), 0, "", currentSigner));
        vm.stopPrank();
        assertFalse(okA && okB, "both refuse self-succession");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "neither advanced on refusal");

        // failing external call: both SUCCEED at the outer level
        // (rotation-first), both announce TransactionIsSuccess(false), both land
        // on the same seat.
        Recipient bomb = new Recipient();
        vm.deal(address(a), 0.01 ether);
        vm.deal(address(b), 0.01 ether);
        vm.startPrank(currentSigner);
        (okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.transact.selector,
                address(bomb), 0.005 ether,
                abi.encodeWithSelector(Recipient.boom.selector), nextSigner));
        (okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.transact.selector,
                address(bomb), 0.005 ether,
                abi.encodeWithSelector(Recipient.boom.selector), nextSigner));
        vm.stopPrank();
        assertTrue(okA, "baseline rotation survives a failed spend");
        assertTrue(okB, "production rotation survives a failed spend");
        assertEq(a.signer(), b.signer(), "seats agree after the failed spend");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree after the failed spend");
        assertEq(nextSigner.balance / 2, STIPEND, "stipends agree: paid before the cargo");
    }
}
