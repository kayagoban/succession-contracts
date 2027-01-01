// Differential equivalence: the production SerialWallet against an
// independent twin (WalletA) driven through the same script. If the
// wallet's behaviour ever drifts from the twin, this test says so.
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
    uint32 constant BLOCK_ORIGIN = 23100000;

    // a small committed list: keys 0,1,2 and one filler
    address[] keys;
    bytes32 root;

    function leafHash(address who, uint256 index) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(keccak256(abi.encode(who)), uint32(index)));
    }

    function nodeHash(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function buildRoot() internal view returns (bytes32) {
        bytes32 h0 = nodeHash(leafHash(keys[0], 0), leafHash(keys[1], 1));
        bytes32 h1 = nodeHash(leafHash(keys[2], 2), leafHash(address(0xF1), 3));
        return nodeHash(h0, h1);
    }

    function proofFor(uint256 index) internal view returns (bytes32[] memory p) {
        bytes32 h0 = nodeHash(leafHash(keys[0], 0), leafHash(keys[1], 1));
        bytes32 h1 = nodeHash(leafHash(keys[2], 2), leafHash(address(0xF1), 3));
        p = new bytes32[](2);
        if (index == 0) { p[0] = leafHash(keys[1], 1); p[1] = h1; }
        else if (index == 1) { p[0] = leafHash(keys[0], 0); p[1] = h1; }
        else if (index == 2) { p[0] = leafHash(address(0xF1), 3); p[1] = h0; }
        else { p[0] = leafHash(keys[2], 2); p[1] = h0; }
    }

    function setUp() public {
        vm.deal(address(this), 100 ether);
        keys.push(currentSigner);
        keys.push(nextSigner);
        keys.push(thirdSigner);
        keys.push(address(0xF1));
        root = buildRoot();

        a = new WalletA{value: 1 ether}(currentSigner, root, STIPEND);
        b = new SerialWallet{value: 1 ether}(currentSigner, root, STIPEND, BLOCK_ORIGIN);
    }

    function test_transactions_matchBaseline() public {
        vm.deal(address(a), 0.1 ether);
        vm.deal(address(b), 0.1 ether);

        vm.prank(currentSigner);
        a.transact(address(0xdead), 0.01 ether, "");
        vm.prank(currentSigner);
        b.transact(address(0xdead), 0.01 ether, "");

        assertEq(address(a).balance, address(b).balance, "treasuries agree");
        assertEq(a.signer(), b.signer(), "signers agree");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree");
    }

    function test_lock_outcomesMatchBaseline() public {
        vm.deal(address(a), 0.1 ether);
        vm.deal(address(b), 0.1 ether);

        vm.prank(currentSigner);
        a.lock(nextSigner, proofFor(1));
        vm.prank(currentSigner);
        b.lock(nextSigner, proofFor(1));

        assertEq(a.signer(), b.signer(), "signer seats agree after lock");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree after lock");
        assertEq(nextSigner.balance / 2, STIPEND, "each wallet delivered the stipend");

        vm.prank(nextSigner);
        a.lock(thirdSigner, proofFor(2));
        vm.prank(nextSigner);
        b.lock(thirdSigner, proofFor(2));

        assertEq(a.signer(), b.signer(), "signer seats agree after lock 2");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "indices agree after lock 2");
    }

    function test_authority_and_failure_paths_matchBaseline() public {
        vm.prank(thirdSigner);
        (bool okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.transact.selector, address(0xdead), 0, ""));
        assertFalse(okA, "baseline refuses a foreign caller");
        (bool okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.transact.selector, address(0xdead), 0, ""));
        assertFalse(okB, "production refuses a foreign caller");

        // a bad proof is refused by both
        vm.startPrank(currentSigner);
        (okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.lock.selector, thirdSigner, proofFor(2)));
        (okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.lock.selector, thirdSigner, proofFor(2)));
        vm.stopPrank();
        assertFalse(okA, "baseline refuses the wrong seat");
        assertFalse(okB, "production refuses the wrong seat");
        assertEq(a.hdPathIndex(), b.hdPathIndex(), "neither advanced on refusal");

        // a failing cargo reverts both, seat unmoved
        Recipient bomb = new Recipient();
        vm.deal(address(a), 0.01 ether);
        vm.deal(address(b), 0.01 ether);
        vm.startPrank(currentSigner);
        (okA, ) = address(a).call(
            abi.encodeWithSelector(WalletA.transact.selector, address(bomb), 0.005 ether,
                abi.encodeWithSelector(Recipient.boom.selector)));
        (okB, ) = address(b).call(
            abi.encodeWithSelector(SerialWallet.transact.selector, address(bomb), 0.005 ether,
                abi.encodeWithSelector(Recipient.boom.selector)));
        vm.stopPrank();
        assertFalse(okA, "baseline reverts on a failed cargo");
        assertFalse(okB, "production reverts on a failed cargo");
        assertEq(a.signer(), b.signer(), "seats agree after the failed spend");
    }
}
