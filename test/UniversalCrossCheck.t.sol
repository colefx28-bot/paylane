// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import "forge-std/Test.sol";
import "../src/UniversalEscrowVault.sol";
// Regression test: worker and contract must agree byte-for-byte on the V2
// typehash and on deriveDealId, or signed intents will fail on-chain.
// Canonical intent values are shared with worker/src/utils/dealIntent.ts
// (see the cross-check in the worker monetization tests).
contract UniversalCrossCheckTest is Test {
    function test_crosscheck() public {
        UniversalEscrowVault.DealIntent memory intent = UniversalEscrowVault.DealIntent({
            buyer: address(0x1111111111111111111111111111111111111111),
            provider: address(0x2222222222222222222222222222222222222222),
            amount: 5_000_000,
            nonce: bytes32(uint256(42)),
            expiry: 1_800_000_000,
            taskType: keccak256("data-labeling"),
            schemaHash: keccak256("{\"type\":\"object\"}"),
            parentDealId: bytes32(0),
            milestones: new uint256[](2),
            referrer: address(0x3333333333333333333333333333333333333333)
        });
        // milestones empty would revert at fund; deriveDealId is pure so it still works
        intent.milestones[0] = 2_500_000;
        intent.milestones[1] = 2_500_000;
        UniversalEscrowVault vault = new UniversalEscrowVault(address(0x036CbD53842c5426634e7929541eC2318f3dCF7e), address(0xFEE5), address(this));
        assertEq(
            vault.UNIVERSAL_DEAL_INTENT_V2_TYPEHASH(),
            0x4dee00e1c72d8f7829cd483fc1ee2d091c6b768ffff463b535b4c09e4c17e7c2,
            "V2 typehash must match the worker's UniversalDealIntentV2 string"
        );
        assertEq(
            vault.deriveDealId(intent),
            0x7bd32b44368046552d933e85c58f5e95587c9a46256cd3d5c139e7376bd18180,
            "deriveDealId must match the worker's deriveUniversalDealId"
        );
    }
}
