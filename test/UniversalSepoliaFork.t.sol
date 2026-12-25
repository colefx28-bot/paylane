// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/UniversalEscrowVault.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// Fork test: runs against LIVE Sepolia state (real USDC contract).
// Run: forge test --use 0.8.24 --fork-url https://sepolia.base.org --match-contract UniversalSepoliaForkTest
// No real Sepolia tx is sent; the fork is local. Buyer/provider are fresh
// keypairs funded with deal() cheatcodes on the fork only.
contract UniversalSepoliaForkTest is Test {
    UniversalEscrowVault vault;
    IERC20 usdc = IERC20(0x036CbD53842c5426634e7929541eC2318f3dCF7e);

    uint256 buyerPk = 0xF07E;
    uint256 providerPk = 0xF07F;
    address buyer;
    address provider;
    address feeSink = address(0xFEE5);
    address relayerOwner = address(0x0517);

    bytes32 constant TYPEHASH = keccak256(
        "UniversalDealIntentV3(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,bytes32 taskType,bytes32 schemaHash,bytes32 parentDealId,uint256[] milestones,address referrer,uint64 deliveryWindow)"
    );

    function setUp() public {
        // Fork-only test: skip (do not fail) on a plain local run where the
        // live Sepolia USDC contract has no code. Run with --fork-url.
        if (address(usdc).code.length == 0) vm.skip(true);
        buyer = vm.addr(buyerPk);
        provider = vm.addr(providerPk);
        vault = new UniversalEscrowVault(address(usdc), feeSink, relayerOwner);
        deal(address(usdc), buyer, 1_000_000_000); // 1,000 USDC on the fork
        vm.prank(buyer);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _intent(uint256 amount, bytes32 nonce) internal view returns (UniversalEscrowVault.DealIntent memory) {
        uint256[] memory ms = new uint256[](2);
        ms[0] = amount / 2;
        ms[1] = amount - amount / 2;
        return UniversalEscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: nonce,
            expiry: uint64(block.timestamp + 1 days),
            taskType: keccak256("data-labeling"),
            schemaHash: keccak256("{\"type\":\"object\"}"),
            parentDealId: bytes32(0),
            milestones: ms,
            referrer: address(0),
            deliveryWindow: 0
        });
    }

    function _sign(UniversalEscrowVault.DealIntent memory intent) internal view returns (bytes memory) {
        bytes32 domainSep = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes("A2AEscrowMonopolyEngine")),
            keccak256(bytes("6")),
            block.chainid,
            address(vault)
        ));
        bytes32 structHash = keccak256(abi.encode(
            TYPEHASH, intent.buyer, intent.provider, intent.amount, intent.nonce,
            intent.expiry, intent.taskType, intent.schemaHash, intent.parentDealId,
            keccak256(abi.encodePacked(intent.milestones)),
            intent.referrer,
            intent.deliveryWindow
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_Fork_MilestoneFlow_OnLiveSepoliaUSDC() public {
        uint256 amount = 20_000_000; // 20 USDC, 2 x 10 USDC milestones
        UniversalEscrowVault.DealIntent memory intent = _intent(amount, bytes32("fork1"));
        bytes memory sig = _sign(intent);
        bytes32 dealId = vault.fund(intent, sig);
        assertEq(usdc.balanceOf(address(vault)), amount);

        uint256 feeBefore = usdc.balanceOf(feeSink); // feeSink may already hold USDC on live Sepolia
        uint256 provBefore = usdc.balanceOf(provider);
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        (uint256 fee0, uint256 net0) = vault.computeFee(10_000_000, true); // 2.0% held fee (deal total 20 USDC < 100)
        assertEq(usdc.balanceOf(provider) - provBefore, net0);
        assertEq(usdc.balanceOf(feeSink) - feeBefore, fee0);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 1);
        assertEq(usdc.balanceOf(provider) - provBefore, net0 * 2);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_Fork_SplitRelease_ChainedDeal() public {
        uint256 amount = 30_000_000;
        UniversalEscrowVault.DealIntent memory intent = _intent(amount, bytes32("fork2"));
        // Contract requires >=1 milestone (NO_MILESTONES on empty). A split-only
        // deal declares one milestone equal to the full amount, then releases
        // it via split instead of releaseMilestone.
        intent.milestones = new uint256[](1);
        intent.milestones[0] = amount;
        bytes memory sig = _sign(intent);
        uint256 feeBeforeSplit = usdc.balanceOf(feeSink);
        bytes32 dealId = vault.fund(intent, sig);

        address[] memory recips = new address[](3);
        recips[0] = provider;
        recips[1] = vm.addr(providerPk + 1);
        recips[2] = vm.addr(providerPk + 2);
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 15_000_000;
        amounts[1] = 10_000_000;
        amounts[2] = 5_000_000;

        vm.prank(relayerOwner);
        vault.releaseSplit(dealId, recips, amounts);
        (uint256 fee, uint256 net) = vault.computeFee(amount, true); // held fee per the Dec-23 schedule (tier on deal total)
        assertEq(usdc.balanceOf(feeSink) - feeBeforeSplit, fee);
        assertEq(usdc.balanceOf(recips[0]) + usdc.balanceOf(recips[1]) + usdc.balanceOf(recips[2]), net);
    }
}
