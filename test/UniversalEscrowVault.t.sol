// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/UniversalEscrowVault.sol";
import "../src/EscrowVault.sol";
import "../src/mocks/MockUSDC.sol";
import "../src/mocks/MockERC1271Wallet.sol";

contract UniversalEscrowVaultTest is Test {
    UniversalEscrowVault vault;
    MockUSDC usdc;

    uint256 buyerPk = 0xB0710;
    uint256 otherPk = 0xBAD;
    address buyer;
    address other;
    address provider = address(0xBEEF);
    address feeSink = address(0xFEE5);
    address relayerOwner = address(0x0517);

    bytes32 constant V1_TYPEHASH = keccak256(
        "DealIntent(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry)"
    );

    bytes32 constant TASK_DATA_LABELING = keccak256("data-labeling");
    bytes32 constant SCHEMA_V1 = keccak256('{"type":"object","required":["label"]}');

    // Mirror of the vault's DealChained event, for vm.expectEmit.
    event DealChained(bytes32 indexed dealId, bytes32 indexed parentDealId, address indexed buyer, address provider);
    // Mirrors of the monetization events, for vm.expectEmit.
    event FeeSplit(bytes32 indexed dealId, address indexed referrer, uint256 referrerShare, uint256 feeSinkShare, uint256 fee);
    event PremiumAgentSet(address indexed agent, bool premium);
    event DisputeRaised(bytes32 indexed dealId, address indexed raiser);
    event DisputeResolved(bytes32 indexed dealId, bool releaseToProvider, address indexed recipient, uint256 amount, uint256 fee, uint256 disputeFee);

    function setUp() public {
        buyer = vm.addr(buyerPk);
        other = vm.addr(otherPk);

        usdc = new MockUSDC();
        vault = new UniversalEscrowVault(address(usdc), feeSink, relayerOwner);

        usdc.mint(buyer, 1_000_000_000_000); // 1,000,000 USDC
        vm.prank(buyer);
        usdc.approve(address(vault), type(uint256).max);
    }

    // ---- signing helpers ----------------------------------------------

    function _domainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("A2AEscrowMonopolyEngine")),
                keccak256(bytes("6")),
                block.chainid,
                address(vault)
            )
        );
    }

    function _structHash(UniversalEscrowVault.DealIntent memory intent) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                vault.UNIVERSAL_DEAL_INTENT_V3_TYPEHASH(),
                intent.buyer,
                intent.provider,
                intent.amount,
                intent.nonce,
                intent.expiry,
                intent.taskType,
                intent.schemaHash,
                intent.parentDealId,
                keccak256(abi.encodePacked(intent.milestones)),
                intent.referrer,
                intent.deliveryWindow
            )
        );
    }

    function _digest(UniversalEscrowVault.DealIntent memory intent) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), _structHash(intent)));
    }

    function _sign(uint256 pk, UniversalEscrowVault.DealIntent memory intent) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _digest(intent));
        return abi.encodePacked(r, s, v);
    }

    function _milestones(uint256 a, uint256 b) internal pure returns (uint256[] memory m) {
        m = new uint256[](2);
        m[0] = a;
        m[1] = b;
    }

    function _singleMilestone(uint256 a) internal pure returns (uint256[] memory m) {
        m = new uint256[](1);
        m[0] = a;
    }

    function _intent(
        uint256 amount,
        uint64 expiry,
        bytes32 nonce,
        uint256[] memory milestones
    ) internal view returns (UniversalEscrowVault.DealIntent memory) {
        return UniversalEscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: nonce,
            expiry: expiry,
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: bytes32(0),
            milestones: milestones,
            referrer: address(0),
            deliveryWindow: 0
        });
    }

    function _fund(
        uint256 amount,
        bytes32 nonce,
        uint256[] memory milestones
    ) internal returns (bytes32 dealId) {
        return _fund(amount, nonce, milestones, uint64(block.timestamp + 1 days));
    }

    function _fund(
        uint256 amount,
        bytes32 nonce,
        uint256[] memory milestones,
        uint64 expiry
    ) internal returns (bytes32 dealId) {
        UniversalEscrowVault.DealIntent memory intent = _intent(amount, expiry, nonce, milestones);
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        return vault.deriveDealId(intent);
    }

    // ==================== milestones: happy paths ====================

    function test_Milestone_HappyPath_TwoMilestones_HighTier() public {
        // 40 USDC total, 20 + 20. Deal total < 100 USDC -> 2.0% HELD fee
        // (schedule decided 2026-12-23; tier picked from the deal total).
        uint256 slice = 20_000_000;
        bytes32 dealId = _fund(40_000_000, bytes32("m1"), _milestones(slice, slice));

        assertEq(usdc.balanceOf(address(vault)), 40_000_000);
        assertEq(usdc.balanceOf(feeSink), 0);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        (uint256 fee, uint256 net) = vault.computeFee(slice, true);
        assertEq(fee, 400_000); // 2.0% held, not 1.5% instant
        assertEq(usdc.balanceOf(feeSink), fee);
        assertEq(usdc.balanceOf(provider), net);
        assertEq(vault.remainingAmount(dealId), slice);

        // Still HELD after a partial release — only the final milestone settles.
        (, , , , UniversalEscrowVault.Status status, , , , , uint256 released, ) = vault.deals(dealId);
        assertEq(uint256(status), uint256(UniversalEscrowVault.Status.HELD));
        assertEq(released, slice);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 1);

        assertEq(usdc.balanceOf(feeSink), fee * 2);
        assertEq(usdc.balanceOf(provider), net * 2);
        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(vault.remainingAmount(dealId), 0);

        (, , , , UniversalEscrowVault.Status finalStatus, , , , , , ) = vault.deals(dealId);
        assertEq(uint256(finalStatus), uint256(UniversalEscrowVault.Status.SETTLED));
    }

    function test_Milestone_TierOnDealTotal_LowSliceHighTier() public {
        // 200 USDC total, 5 + 195. Tier is picked from the DEAL TOTAL
        // (200 >= 100 -> 1.5% HELD), NOT from the 5 USDC slice. Decided
        // 2026-11-10 (tier on total); held tier threshold moved to
        // 100 USDC on 2026-12-23.
        bytes32 dealId = _fund(200_000_000, bytes32("m2"), _milestones(5_000_000, 195_000_000));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        // 75,000 on the 5 USDC slice at the deal-total tier (NOT 100,000 at the slice tier).
        assertEq(usdc.balanceOf(feeSink), 75_000);
        assertEq(usdc.balanceOf(provider), 4_925_000);
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 1);

        // 75,000 + 2,925,000 = 3,000,000 total fee (1.5% of 200 USDC).
        assertEq(usdc.balanceOf(feeSink), 3_000_000);
        assertEq(usdc.balanceOf(provider), 197_000_000);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_Milestone_TierOnDealTotal_SmallDealStillLowTier() public {
        // 8 USDC total, 4 + 4. Deal total < 100 -> the low tier (2% HELD)
        // still applies: tier-on-total does not hand small deals the
        // high-tier rate, it only stops large deals gaming the low tier.
        uint256 slice = 4_000_000;
        bytes32 dealId = _fund(8_000_000, bytes32("m2b"), _milestones(slice, slice));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 1);

        // 80,000 per slice x 2 = 160,000 total fee (2% of 8 USDC).
        assertEq(usdc.balanceOf(feeSink), 160_000);
        assertEq(usdc.balanceOf(provider), 7_840_000);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_QuoteFee_MilestoneSlice_TierOnDealTotal() public {
        // 5-arg quoteFee: fee on the slice (5 USDC), tier on the deal total.
        (uint256 fee, uint256 net, , , uint256 bps) =
            vault.quoteFee(buyer, 5_000_000, true, false, 200_000_000);
        assertEq(bps, 150); // deal total 200 -> high tier (>= 100 USDC)
        assertEq(fee, 75_000);
        assertEq(net, 4_925_000);
        // Same slice inside an 8 USDC deal stays on the low tier.
        (fee, net, , , bps) = vault.quoteFee(buyer, 5_000_000, true, false, 8_000_000);
        assertEq(bps, 200);
        assertEq(fee, 100_000);
        assertEq(net, 4_900_000);
        // 4-arg quote (no tier override) still tiers on the quoted amount.
        (fee, , , , bps) = vault.quoteFee(buyer, 5_000_000, true, false);
        assertEq(bps, 200);
    }

    function test_Fund_LocksFullPrincipal_NoFeeTaken() public {
        bytes32 dealId = _fund(40_000_000, bytes32("m3"), _milestones(20_000_000, 20_000_000));
        assertEq(usdc.balanceOf(address(vault)), 40_000_000);
        assertEq(usdc.balanceOf(feeSink), 0);
        (, , , , UniversalEscrowVault.Status status, , , , , , ) = vault.deals(dealId);
        assertEq(uint256(status), uint256(UniversalEscrowVault.Status.HELD));
    }

    // ==================== milestones: reverts ====================

    function test_Milestone_OutOfOrder_Reverts() public {
        bytes32 dealId = _fund(40_000_000, bytes32("m4"), _milestones(20_000_000, 20_000_000));

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("MILESTONE_OUT_OF_ORDER"));
        vault.releaseMilestone(dealId, 1); // milestone 1 before milestone 0
    }

    function test_Milestone_DoubleRelease_Reverts() public {
        bytes32 dealId = _fund(40_000_000, bytes32("m5"), _milestones(20_000_000, 20_000_000));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("MILESTONE_OUT_OF_ORDER"));
        vault.releaseMilestone(dealId, 0); // already released; next is 1
    }

    function test_Milestone_ReleaseAfterSettled_Reverts() public {
        bytes32 dealId = _fund(10_000_000, bytes32("m6"), _singleMilestone(10_000_000));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.releaseMilestone(dealId, 0);
    }

    function test_Milestone_OnlyOwnerCanRelease() public {
        bytes32 dealId = _fund(40_000_000, bytes32("m7"), _milestones(20_000_000, 20_000_000));

        vm.prank(other);
        vm.expectRevert();
        vault.releaseMilestone(dealId, 0);
    }

    function test_Fund_MilestoneSumMismatch_Reverts() public {
        // Amount 40 USDC but milestones sum to 30 USDC.
        UniversalEscrowVault.DealIntent memory intent =
            _intent(40_000_000, uint64(block.timestamp + 1 days), bytes32("m8"), _milestones(20_000_000, 10_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert(bytes("MILESTONE_SUM_MISMATCH"));
        vault.fund(intent, sig);
    }

    function test_Fund_EmptyMilestones_Reverts() public {
        UniversalEscrowVault.DealIntent memory intent = _intent(
            40_000_000, uint64(block.timestamp + 1 days), bytes32("m9"), new uint256[](0)
        );
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert(bytes("NO_MILESTONES"));
        vault.fund(intent, sig);
    }

    function test_Fund_RevertsOnReplayedDealId() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(40_000_000, uint64(block.timestamp + 1 days), bytes32("m10"), _milestones(20_000_000, 20_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fund(intent, sig);

        vm.expectRevert(bytes("DEAL_EXISTS"));
        vault.fund(intent, sig);
    }

    // ==================== split release ====================

    function test_Split_ThreeRecipients_ExactProRata_SingleFee() public {
        // 30 USDC held, split 15 / 10 / 5. Total < 100 -> 2% held fee ONCE on the total.
        address r1 = address(0xA11CE);
        address r2 = address(0xB0B);
        address r3 = address(0xC10C);
        bytes32 dealId = _fund(30_000_000, bytes32("s1"), _singleMilestone(30_000_000));

        address[] memory recipients = new address[](3);
        recipients[0] = r1;
        recipients[1] = r2;
        recipients[2] = r3;
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 15_000_000;
        amounts[1] = 10_000_000;
        amounts[2] = 5_000_000;

        vm.prank(relayerOwner);
        vault.releaseSplit(dealId, recipients, amounts);

        // Fee once: 2.0% HELD of 30,000,000 = 600,000. Net 29,400,000 split pro-rata.
        assertEq(usdc.balanceOf(feeSink), 600_000);
        assertEq(usdc.balanceOf(r1), 14_700_000); // 50% of net
        assertEq(usdc.balanceOf(r2), 9_800_000);  // 33.33% of net
        assertEq(usdc.balanceOf(r3), 4_900_000);  // 16.67% of net
        assertEq(usdc.balanceOf(r1) + usdc.balanceOf(r2) + usdc.balanceOf(r3), 29_400_000);
        assertEq(usdc.balanceOf(address(vault)), 0);

        (, , , , UniversalEscrowVault.Status status, , , , , uint256 released, ) = vault.deals(dealId);
        assertEq(uint256(status), uint256(UniversalEscrowVault.Status.SETTLED));
        assertEq(released, 30_000_000);
    }

    function test_Split_DustGoesToLastRecipient_SumsExactly() public {
        // 10,000,001 total (< 100 USDC tier -> 2.0% HELD fee = 200,000, net 9,800,001).
        // Thirds do not divide evenly: dust must land on the last recipient and
        // the three nets must still sum exactly to the net.
        uint256 total = 10_000_001;
        bytes32 dealId = _fund(total, bytes32("s2"), _singleMilestone(total));

        address r1 = address(0xA11CE);
        address r2 = address(0xB0B);
        address r3 = address(0xC10C);
        address[] memory recipients = new address[](3);
        recipients[0] = r1;
        recipients[1] = r2;
        recipients[2] = r3;
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 3_333_334;
        amounts[1] = 3_333_333;
        amounts[2] = 3_333_334;

        vm.prank(relayerOwner);
        vault.releaseSplit(dealId, recipients, amounts);

        (uint256 fee, uint256 net) = vault.computeFee(total, true);
        assertEq(fee, 200_000);
        assertEq(usdc.balanceOf(feeSink), fee);
        assertEq(usdc.balanceOf(r1), (amounts[0] * net) / total);
        assertEq(usdc.balanceOf(r2), (amounts[1] * net) / total);
        // Last recipient absorbs the dust.
        assertEq(
            usdc.balanceOf(r1) + usdc.balanceOf(r2) + usdc.balanceOf(r3),
            net
        );
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_Split_SumMismatch_Reverts() public {
        bytes32 dealId = _fund(30_000_000, bytes32("s3"), _singleMilestone(30_000_000));

        address[] memory recipients = new address[](2);
        recipients[0] = address(0xA11CE);
        recipients[1] = address(0xB0B);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 15_000_000;
        amounts[1] = 10_000_000; // sums to 25M, held is 30M

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("SPLIT_SUM_MISMATCH"));
        vault.releaseSplit(dealId, recipients, amounts);
    }

    function test_Split_LengthMismatch_Reverts() public {
        bytes32 dealId = _fund(30_000_000, bytes32("s4"), _singleMilestone(30_000_000));

        address[] memory recipients = new address[](2);
        recipients[0] = address(0xA11CE);
        recipients[1] = address(0xB0B);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 30_000_000;

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("LENGTH_MISMATCH"));
        vault.releaseSplit(dealId, recipients, amounts);
    }

    function test_Split_OnlyOwnerCanCall() public {
        bytes32 dealId = _fund(30_000_000, bytes32("s5"), _singleMilestone(30_000_000));

        address[] memory recipients = new address[](1);
        recipients[0] = provider;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 30_000_000;

        vm.prank(other);
        vm.expectRevert();
        vault.releaseSplit(dealId, recipients, amounts);
    }

    function test_Split_AfterPartialMilestone_SplitsRemainderOnly() public {
        // Fund 40 (20+20), release milestone 0, then split the 20 remainder
        // across two downstream agents: 12 / 8. Fee once on the 20 remainder.
        bytes32 dealId = _fund(40_000_000, bytes32("s6"), _milestones(20_000_000, 20_000_000));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 19_600_000); // 20M - 2.0% held fee (deal total 40 < 100)
        assertEq(usdc.balanceOf(feeSink), 400_000);

        address r1 = address(0xA11CE);
        address r2 = address(0xB0B);
        address[] memory recipients = new address[](2);
        recipients[0] = r1;
        recipients[1] = r2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 12_000_000;
        amounts[1] = 8_000_000;

        vm.prank(relayerOwner);
        vault.releaseSplit(dealId, recipients, amounts);

        // Fee on the 20M remainder = 400,000; net 19,600,000 split 60/40.
        assertEq(usdc.balanceOf(feeSink), 800_000);
        assertEq(usdc.balanceOf(r1), 11_760_000);
        assertEq(usdc.balanceOf(r2), 7_840_000);
        assertEq(usdc.balanceOf(address(vault)), 0);

        (, , , , UniversalEscrowVault.Status status, , , , , , ) = vault.deals(dealId);
        assertEq(uint256(status), uint256(UniversalEscrowVault.Status.SETTLED));
    }

    // ==================== refund: unreleased remainder only ====================

    function test_Refund_ReturnsOnlyUnreleasedRemainder_AfterExpiry() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fund(40_000_000, bytes32("r1"), _milestones(20_000_000, 20_000_000), expiry);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0); // provider got 19.6M net, fee 400k (2% held)

        vm.warp(expiry + 1);

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.prank(other); // permissionless
        vault.refund(dealId);

        // Only the 20M unreleased remainder comes back — NOT the full 40M.
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + 20_000_000);
        assertEq(usdc.balanceOf(provider), 19_600_000);
        assertEq(usdc.balanceOf(feeSink), 400_000);
        assertEq(usdc.balanceOf(address(vault)), 0);

        (, , , , UniversalEscrowVault.Status status, , , , , , ) = vault.deals(dealId);
        assertEq(uint256(status), uint256(UniversalEscrowVault.Status.REFUNDED));
    }

    function test_Refund_RevertsBeforeExpiry() public {
        bytes32 dealId = _fund(40_000_000, bytes32("r2"), _milestones(20_000_000, 20_000_000));

        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);
    }

    // ==================== chaining ====================

    function test_ChainedDeal_RecordsParentDealId_AndEmitsEvent() public {
        bytes32 parentDealId = keccak256("parent-deal");
        UniversalEscrowVault.DealIntent memory intent = UniversalEscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: 20_000_000,
            nonce: bytes32("c1"),
            expiry: uint64(block.timestamp + 1 days),
            taskType: keccak256("compute"),
            schemaHash: keccak256("schema-compute-v1"),
            parentDealId: parentDealId,
            milestones: _singleMilestone(20_000_000),
            referrer: address(0),
            deliveryWindow: 0
        });
        bytes memory sig = _sign(buyerPk, intent);
        bytes32 dealId = vault.deriveDealId(intent);

        vm.expectEmit(true, true, true, true, address(vault));
        emit DealChained(dealId, parentDealId, buyer, provider);

        vault.fund(intent, sig);

        (, , , , , bytes32 taskType, bytes32 schemaHash, bytes32 storedParent, , , ) = vault.deals(dealId);
        assertEq(storedParent, parentDealId);
        assertEq(taskType, keccak256("compute"));
        assertEq(schemaHash, keccak256("schema-compute-v1"));
    }

    function test_RootDeal_ParentDealIdIsZero() public {
        bytes32 dealId = _fund(20_000_000, bytes32("c2"), _singleMilestone(20_000_000));

        (, , , , , , , bytes32 storedParent, , , ) = vault.deals(dealId);
        assertEq(storedParent, bytes32(0));
    }

    function test_ChainedDeal_ParentNeedNotExistOnChain() public {
        // Chaining is worker-orchestrated: the parent may live in another
        // vault or not be funded yet. Recording the linkage must not revert.
        bytes32 dealId = _fund(20_000_000, bytes32("c3"), _singleMilestone(20_000_000));
        (, , , , , , , bytes32 storedParent, , , ) = vault.deals(dealId);
        assertEq(storedParent, bytes32(0));

        UniversalEscrowVault.DealIntent memory intent = UniversalEscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: 20_000_000,
            nonce: bytes32("c4"),
            expiry: uint64(block.timestamp + 1 days),
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: keccak256("nonexistent-parent"),
            milestones: _singleMilestone(20_000_000),
            referrer: address(0),
            deliveryWindow: 0
        });
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig); // must not revert
        bytes32 childId = vault.deriveDealId(intent);
        (, , , , , , , bytes32 childParent, , , ) = vault.deals(childId);
        assertEq(childParent, keccak256("nonexistent-parent"));
    }

    // ==================== v1 / v2 confusion-proofing ====================

    function test_V1Intent_CannotValidateOnV2() public {
        // A signature over the v1 struct (no taskType/schemaHash/parent/
        // milestones) must fail against this contract, and vice versa the
        // typehashes must differ.
        EscrowVault v1 = new EscrowVault(address(usdc), feeSink, relayerOwner);
        assertTrue(vault.UNIVERSAL_DEAL_INTENT_TYPEHASH() != v1.DEAL_INTENT_TYPEHASH());
        assertTrue(vault.UNIVERSAL_DEAL_INTENT_TYPEHASH() != V1_TYPEHASH);

        // Sign the v1 struct hash against THIS vault's domain separator.
        bytes32 v1StructHash = keccak256(
            abi.encode(V1_TYPEHASH, buyer, provider, 5_000_000, bytes32("v1sig"), uint64(block.timestamp + 1 hours))
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), v1StructHash));
        (uint8 vSig, bytes32 r, bytes32 s) = vm.sign(buyerPk, digest);
        bytes memory v1sig = abi.encodePacked(r, s, vSig);

        UniversalEscrowVault.DealIntent memory v2intent = _intent(
            5_000_000, uint64(block.timestamp + 1 hours), bytes32("v1sig"), _singleMilestone(5_000_000)
        );

        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(v2intent, v1sig);
    }

    function test_V2Intent_CannotValidateOnV1() public {
        // Mirror check: a v2-signed intent must fail on the v1 contract.
        // (Guards the other direction of the same confusion class.)
        EscrowVault v1 = new EscrowVault(address(usdc), feeSink, relayerOwner);
        vm.prank(buyer);
        usdc.approve(address(v1), type(uint256).max);

        UniversalEscrowVault.DealIntent memory v2intent = _intent(
            5_000_000, uint64(block.timestamp + 1 hours), bytes32("v2sig"), _singleMilestone(5_000_000)
        );
        bytes memory v2sig = _sign(buyerPk, v2intent);

        EscrowVault.DealIntent memory v1intent = EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: 5_000_000,
            nonce: bytes32("v2sig"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: 1, // MODE_HELD — v1 binds the settlement mode into the signed struct (2026-12-24)
            deliveryWindow: 0
        });

        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        v1.fund(v1intent, v2sig);
    }

    // ==================== pause semantics (v2 mirrors v1) ====================

    function test_Pause_BlocksFund_ButNotMilestoneReleaseOrRefund() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fund(40_000_000, bytes32("p1"), _milestones(20_000_000, 20_000_000), expiry);

        vm.prank(relayerOwner);
        vault.pause();

        // New funding blocked.
        UniversalEscrowVault.DealIntent memory intent =
            _intent(20_000_000, uint64(block.timestamp + 1 days), bytes32("p2"), _singleMilestone(20_000_000));
        bytes memory sig = _sign(buyerPk, intent);
        vm.expectRevert();
        vault.fund(intent, sig);

        // Milestone release still works while paused.
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 19_600_000); // 20M - 2.0% held fee

        // Refund of the remainder still works while paused.
        vm.warp(expiry + 1);
        vault.refund(dealId);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_RenounceOwnership_AlwaysReverts() public {
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("RENOUNCE_DISABLED"));
        vault.renounceOwnership();
    }

    // ==================== monetization: helpers ====================

    address referrer = address(0xEEF);

    function _intentRef(
        uint256 amount,
        uint64 expiry,
        bytes32 nonce,
        uint256[] memory milestones,
        address ref
    ) internal view returns (UniversalEscrowVault.DealIntent memory) {
        return UniversalEscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: nonce,
            expiry: expiry,
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: bytes32(0),
            milestones: milestones,
            referrer: ref,
            deliveryWindow: 0
        });
    }

    function _fundRef(
        uint256 amount,
        bytes32 nonce,
        uint256[] memory milestones,
        address ref
    ) internal returns (bytes32 dealId) {
        UniversalEscrowVault.DealIntent memory intent =
            _intentRef(amount, uint64(block.timestamp + 1 days), nonce, milestones, ref);
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        return vault.deriveDealId(intent);
    }

    // Fund + release a single-milestone deal, crediting `amount` to volume.
    function _settleVolume(uint256 amount, bytes32 nonce) internal {
        bytes32 dealId = _fund(amount, nonce, _singleMilestone(amount));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
    }

    function _status(bytes32 dealId) internal view returns (UniversalEscrowVault.Status) {
        (, , , , UniversalEscrowVault.Status status, , , , , , ) = vault.deals(dealId);
        return status;
    }

    // ==================== fee table: instant vs held ====================

    function test_FeeTable_InstantVsHeld() public {
        // Schedule decided 2026-12-23: instant 150 bps flat; held 200 bps
        // under 100 USDC, 150 bps at 100 USDC and above.
        // 1 USDC
        (uint256 f, uint256 n) = vault.computeFee(1_000_000);
        assertEq(f, 15_000); assertEq(n, 985_000);
        (f, n) = vault.computeFee(1_000_000, true);
        assertEq(f, 20_000); assertEq(n, 980_000);
        // 10 USDC
        (f, n) = vault.computeFee(10_000_000);
        assertEq(f, 150_000); assertEq(n, 9_850_000);
        (f, n) = vault.computeFee(10_000_000, true);
        assertEq(f, 200_000); assertEq(n, 9_800_000);
        // 100 USDC
        (f, n) = vault.computeFee(100_000_000);
        assertEq(f, 1_500_000); assertEq(n, 98_500_000);
        (f, n) = vault.computeFee(100_000_000, true);
        assertEq(f, 1_500_000); assertEq(n, 98_500_000);
        // 1,000 USDC
        (f, n) = vault.computeFee(1_000_000_000);
        assertEq(f, 15_000_000); assertEq(n, 985_000_000);
        (f, n) = vault.computeFee(1_000_000_000, true);
        assertEq(f, 15_000_000); assertEq(n, 985_000_000);

        // Held is strictly higher than instant below 100 USDC and EQUAL at
        // 100 USDC and above (both schedules are 150 bps there — that is
        // the decided schedule, not a bug).
        uint256[] memory amounts = new uint256[](4);
        amounts[0] = 1_000_000;
        amounts[1] = 10_000_000;
        amounts[2] = 100_000_000;
        amounts[3] = 1_000_000_000;
        for (uint256 i = 0; i < amounts.length; i++) {
            (uint256 fi, ) = vault.computeFee(amounts[i]);
            (uint256 fh, ) = vault.computeFee(amounts[i], true);
            assertGe(fh, fi);
            if (amounts[i] < 100_000_000) {
                assertGt(fh, fi);
            } else {
                assertEq(fh, fi);
            }
        }

        // Old computeFee(amount) wrapper still returns the instant fee.
        (uint256 fw, ) = vault.computeFee(10_000_000);
        assertEq(fw, 150_000);
        // feeBpsFor with zero volume / no premium equals the base schedule.
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 150);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, true), 200);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, false), 150);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, true), 200);
    }

    function test_ComputeFee_MinFee_AndCapAtAmount() public view {
        // 0.1 USDC instant: raw fee 1,500 is above the instant minimum
        // (1,000 = 0.001 USDC, since 2026-12-24) -> percentage stands.
        (uint256 fee, uint256 net) = vault.computeFee(100_000);
        assertEq(fee, 1_500);
        assertEq(net, 98_500);
        // 0.1 USDC held: raw fee 2,000 is below the held minimum
        // (10,000 = 0.01 USDC) -> fee is exactly MIN_FEE_HELD.
        (fee, net) = vault.computeFee(100_000, true);
        assertEq(fee, 10_000);
        assertEq(net, 90_000);
        // 0.005 USDC instant: raw fee 75 -> instant minimum 1,000 binds.
        (fee, net) = vault.computeFee(5_000);
        assertEq(fee, 1_000);
        assertEq(net, 4_000);
        // 0.005 USDC held (sub-cent): held minimum capped at the amount.
        (fee, net) = vault.computeFee(5_000, true);
        assertEq(fee, 5_000);
        assertEq(net, 0);
        // 0.0005 USDC instant: below even the instant minimum -> capped
        // at the amount itself.
        (fee, net) = vault.computeFee(500);
        assertEq(fee, 500);
        assertEq(net, 0);
        // Premium still pays 0 — the minimum never resurrects a fee.
        // (Exercised via quoteFee in test_QuoteFee_ExactBreakdown.)
    }

    function test_HeldFee_MilestoneChargesHeldNotInstant() public {
        bytes32 dealId = _fund(10_000_000, bytes32("hf1"), _singleMilestone(10_000_000));

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        assertEq(usdc.balanceOf(feeSink), 200_000); // 2.0% held, NOT 1.5% instant
        assertEq(usdc.balanceOf(provider), 9_800_000);
    }

    // ==================== volume tiers ====================

    function test_VolumeDiscount_Tier1_Minus50Bps() public {
        // No volume yet: base bps, and funding (not settling) changes nothing.
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 150);
        assertEq(vault.volumeByBuyer(buyer), 0);
        bytes32 pending = _fund(5_000_000, bytes32("v1p"), _singleMilestone(5_000_000));
        assertEq(vault.volumeByBuyer(buyer), 0);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 150);

        // Settle 10,000 USDC of volume (the pending deal's release counts too).
        _settleVolume(10_000_000_000, bytes32("v1a"));
        vm.prank(relayerOwner);
        vault.releaseMilestone(pending, 0);
        assertEq(vault.volumeByBuyer(buyer), 10_005_000_000);

        // -50 bps on both schedules.
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 100);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, true), 150);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, false), 100);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, true), 150);

        // The discount applies to the fee actually charged on the next release.
        bytes32 dealId = _fund(1_000_000, bytes32("v1b"), _singleMilestone(1_000_000));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 9_850_000_000 + 4_925_000 + 985_000); // 10k deal net (1.5% held) + 5 USDC deal net (150 bps held after -50 discount) + 1 USDC net (150 bps held after discount)
    }

    function test_VolumeDiscount_Tier2_Minus100Bps() public {
        // NOTE (2026-12-23 schedule): base rates are now 150/200/150, so the
        // deepest discount (-100 bps) bottoms out at 50 bps — the 25 bps
        // MIN_FEE_BPS floor no longer binds. The floor logic is retained in
        // feeBpsFor; this test pins the discounted rates that ARE reachable.
        assertEq(vault.feeBpsFor(buyer, 10_000_000, false), 150);

        _settleVolume(100_000_000_000, bytes32("v2a")); // 100,000 USDC settled
        assertEq(vault.volumeByBuyer(buyer), 100_000_000_000);

        // -100 bps on both schedules.
        assertEq(vault.feeBpsFor(buyer, 10_000_000, false), 50);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, true), 100);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 50);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, true), 100);

        // Discounted rate on a real release: 10 USDC held at 100 bps = 100,000.
        bytes32 dealId = _fund(10_000_000, bytes32("v2b"), _singleMilestone(10_000_000));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 98_500_000_000 + 9_900_000); // 100k deal net + 10 USDC net
    }

    // ==================== premium ====================

    function test_Premium_PaysZeroFee_CheckedAtSettlement() public {
        vm.prank(other);
        vm.expectRevert();
        vault.setPremiumAgent(buyer, true); // only owner

        // Premium granted AFTER funding but BEFORE release still means 0 fee:
        // status is checked at settlement time, not fund time.
        bytes32 dealId = _fund(10_000_000, bytes32("pr1"), _singleMilestone(10_000_000));
        vm.prank(relayerOwner);
        vault.setPremiumAgent(buyer, true);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 0);
        assertEq(vault.feeBpsFor(buyer, 10_000_000, true), 0);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 10_000_000); // full principal, no fee
        assertEq(usdc.balanceOf(feeSink), 0);
        assertEq(vault.volumeByBuyer(buyer), 10_000_000); // volume still credited

        // Flag off again: fees resume.
        vm.prank(relayerOwner);
        vault.setPremiumAgent(buyer, false);
        assertEq(vault.feeBpsFor(buyer, 1_000_000, false), 150);
    }

    // ==================== referral fee-share ====================

    function test_Referral_Split20_80() public {
        bytes32 dealId = _fundRef(10_000_000, bytes32("rf1"), _singleMilestone(10_000_000), referrer);

        vm.expectEmit(true, true, false, true, address(vault));
        emit FeeSplit(dealId, referrer, 40_000, 160_000, 200_000);

        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        // Held fee 200,000 on 10 USDC (2%): 20% (40,000) to referrer, 80% (160,000) to feeSink.
        assertEq(usdc.balanceOf(referrer), 40_000);
        assertEq(usdc.balanceOf(feeSink), 160_000);
        assertEq(usdc.balanceOf(provider), 9_800_000);
    }

    function test_Referral_ZeroSelfProvider_AllToFeeSink() public {
        // Zero referrer.
        bytes32 d0 = _fundRef(10_000_000, bytes32("rf2"), _singleMilestone(10_000_000), address(0));
        vm.prank(relayerOwner);
        vault.releaseMilestone(d0, 0);
        assertEq(usdc.balanceOf(feeSink), 200_000);
        assertEq(usdc.balanceOf(referrer), 0);

        // Referrer == buyer.
        bytes32 d1 = _fundRef(10_000_000, bytes32("rf3"), _singleMilestone(10_000_000), buyer);
        vm.prank(relayerOwner);
        vault.releaseMilestone(d1, 0);
        assertEq(usdc.balanceOf(feeSink), 400_000);

        // Referrer == provider (provider must not self-refer).
        bytes32 d2 = _fundRef(10_000_000, bytes32("rf4"), _singleMilestone(10_000_000), provider);
        vm.prank(relayerOwner);
        vault.releaseMilestone(d2, 0);
        assertEq(usdc.balanceOf(feeSink), 600_000);
        assertEq(usdc.balanceOf(provider), 9_800_000 * 3);
    }

    // ==================== quoteFee ====================

    function test_QuoteFee_ExactBreakdown() public {
        (uint256 fee, uint256 net, uint256 refShare, uint256 sinkShare, uint256 bps) =
            vault.quoteFee(buyer, 1_000_000, false, true);
        assertEq(fee, 15_000); assertEq(net, 985_000);
        assertEq(refShare, 3_000); assertEq(sinkShare, 12_000); assertEq(bps, 150);

        (fee, net, refShare, sinkShare, bps) = vault.quoteFee(buyer, 10_000_000, true, true);
        assertEq(fee, 200_000); assertEq(net, 9_800_000);
        assertEq(refShare, 40_000); assertEq(sinkShare, 160_000); assertEq(bps, 200);

        (fee, net, refShare, sinkShare, bps) = vault.quoteFee(buyer, 10_000_000, true, false);
        assertEq(fee, 200_000); assertEq(refShare, 0); assertEq(sinkShare, 200_000);

        // Premium: everything zero except the net.
        vm.prank(relayerOwner);
        vault.setPremiumAgent(buyer, true);
        (fee, net, refShare, sinkShare, bps) = vault.quoteFee(buyer, 10_000_000, true, true);
        assertEq(fee, 0); assertEq(net, 10_000_000);
        assertEq(refShare, 0); assertEq(sinkShare, 0); assertEq(bps, 0);
    }

    // ==================== V2 intent invalidates old universal intents ====================

    function test_V2Intent_OldUniversalIntentInvalid() public {
        bytes32 oldTypehash = keccak256(
            "UniversalDealIntent(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,bytes32 taskType,bytes32 schemaHash,bytes32 parentDealId,uint256[] milestones)"
        );
        assertTrue(vault.UNIVERSAL_DEAL_INTENT_V2_TYPEHASH() != oldTypehash);
        assertTrue(vault.UNIVERSAL_DEAL_INTENT_TYPEHASH() != oldTypehash);

        // Sign the OLD struct (no referrer) and try to fund the V2 intent.
        UniversalEscrowVault.DealIntent memory intent =
            _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("old1"), _singleMilestone(5_000_000));
        bytes32 structHash = keccak256(abi.encode(
            oldTypehash, intent.buyer, intent.provider, intent.amount, intent.nonce,
            intent.expiry, intent.taskType, intent.schemaHash, intent.parentDealId,
            keccak256(abi.encodePacked(intent.milestones))
        ));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, digest);
        bytes memory oldSig = abi.encodePacked(r, s, v);

        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(intent, oldSig);
    }

    // ==================== disputes ====================

    function test_Dispute_RaiseByBuyerOrProvider_StrangerReverts_OnceOnly() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dp1"), _singleMilestone(10_000_000));

        vm.prank(other);
        vm.expectRevert(bytes("NOT_PARTY"));
        vault.raiseDispute(dealId);

        vm.expectEmit(true, true, false, false, address(vault));
        emit DisputeRaised(dealId, buyer);
        vm.prank(buyer);
        vault.raiseDispute(dealId);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.DISPUTED));

        // Frozen: no release, no split, no refund (until the dispute
        // deadline passes), no second dispute.
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.releaseMilestone(dealId, 0);
        vm.expectRevert(bytes("DISPUTE_NOT_TIMED_OUT"));
        vault.refund(dealId);
        vm.prank(buyer);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.raiseDispute(dealId);

        // Provider can raise on a fresh deal.
        bytes32 dealId2 = _fund(10_000_000, bytes32("dp2"), _singleMilestone(10_000_000));
        vm.prank(provider);
        vault.raiseDispute(dealId2);
        assertEq(uint256(_status(dealId2)), uint256(UniversalEscrowVault.Status.DISPUTED));
    }

    // Regression (it44 + Carlos/Zealynx, 2026-12-28): a dispute raised
    // AFTER refundOpensAt froze the buyer's free full-principal refund
    // for DISPUTE_TIMEOUT and resolveDispute could still pay the
    // provider. Late disputes must revert; the refund path owns the
    // deal once the window opens. Early disputes still work.
    function test_Dispute_LateRaiseReverts_EarlyRaiseWorks_RefundStaysFree() public {
        // Early: at exactly refundOpensAt the gate is still open (<=).
        bytes32 early = _fund(10_000_000, bytes32("dpLate0"), _singleMilestone(10_000_000));
        vm.warp(vault.refundOpensAt(early));
        vm.prank(provider);
        vault.raiseDispute(early);
        assertEq(uint256(_status(early)), uint256(UniversalEscrowVault.Status.DISPUTED));

        // Late: one second past refundOpensAt, neither party can dispute.
        bytes32 dealId = _fund(10_000_000, bytes32("dpLate1"), _singleMilestone(10_000_000));
        uint256 buyerBefore = usdc.balanceOf(buyer);
        vm.warp(vault.refundOpensAt(dealId) + 1);

        vm.prank(provider);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.raiseDispute(dealId);

        vm.prank(buyer);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.raiseDispute(dealId);

        // Relayed form hits the same gate in _raiseDispute.
        bytes32 structHash = keccak256(abi.encode(vault.DISPUTE_RAISE_TYPEHASH(), dealId, buyer));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(buyerPk, digest);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.raiseDisputeWithSig(dealId, buyer, abi.encodePacked(r, s, v));

        // Deal untouched: still HELD, refund pays full principal, no fee.
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.HELD));
        vault.refund(dealId);
        assertEq(usdc.balanceOf(buyer), buyerBefore + 10_000_000);
        assertEq(usdc.balanceOf(provider), 0);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.REFUNDED));
    }

    function test_Dispute_ResolveToProvider_NetMinusDisputeFee_ReferrerGetsNothing() public {
        bytes32 dealId = _fundRef(10_000_000, bytes32("dp3"), _singleMilestone(10_000_000), referrer);

        vm.prank(buyer);
        vault.raiseDispute(dealId);

        vm.prank(other);
        vm.expectRevert();
        vault.resolveDispute(dealId, true); // only owner arbitrates

        vm.prank(relayerOwner);
        vault.resolveDispute(dealId, true);

        // Normal held fee 200,000 + dispute fee 100,000 = 300,000 to feeSink in full.
        // Provider: 10,000,000 - 200,000 - 100,000 = 9,700,000. Referrer: 0.
        assertEq(usdc.balanceOf(provider), 9_700_000);
        assertEq(usdc.balanceOf(feeSink), 300_000);
        assertEq(usdc.balanceOf(referrer), 0);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.SETTLED));
        assertEq(vault.volumeByBuyer(buyer), 10_000_000);
    }

    function test_Dispute_ResolveToBuyer_RefundMinusDisputeFeeOnly() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dp4"), _singleMilestone(10_000_000));
        uint256 buyerBefore = usdc.balanceOf(buyer);

        vm.prank(provider);
        vault.raiseDispute(dealId);

        vm.prank(relayerOwner);
        vault.resolveDispute(dealId, false);

        // Buyer: 10,000,000 - 100,000 dispute fee = 9,900,000. No normal fee on a refund.
        assertEq(usdc.balanceOf(buyer), buyerBefore + 9_900_000);
        assertEq(usdc.balanceOf(feeSink), 100_000);
        assertEq(usdc.balanceOf(provider), 0);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.REFUNDED));
        assertEq(vault.volumeByBuyer(buyer), 0); // a refund is not settled volume
    }

    function test_Dispute_PremiumStillPaysDisputeFee() public {
        vm.prank(relayerOwner);
        vault.setPremiumAgent(buyer, true);

        // Resolve to buyer: dispute fee applies even though the normal fee is 0.
        bytes32 d1 = _fund(10_000_000, bytes32("dp5"), _singleMilestone(10_000_000));
        uint256 buyerBefore = usdc.balanceOf(buyer);
        vm.prank(buyer);
        vault.raiseDispute(d1);
        vm.prank(relayerOwner);
        vault.resolveDispute(d1, false);
        assertEq(usdc.balanceOf(buyer), buyerBefore + 9_900_000);
        assertEq(usdc.balanceOf(feeSink), 100_000);

        // Resolve to provider: provider gets remainder minus dispute fee only.
        bytes32 d2 = _fund(10_000_000, bytes32("dp6"), _singleMilestone(10_000_000));
        vm.prank(buyer);
        vault.raiseDispute(d2);
        vm.prank(relayerOwner);
        vault.resolveDispute(d2, true);
        assertEq(usdc.balanceOf(provider), 9_900_000);
        assertEq(usdc.balanceOf(feeSink), 200_000);
    }

    function test_Dispute_NormalRefundStillFreeAndFull() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fund(10_000_000, bytes32("dp7"), _singleMilestone(10_000_000), expiry);
        uint256 buyerBefore = usdc.balanceOf(buyer);

        vm.warp(expiry + 1);
        vault.refund(dealId);

        assertEq(usdc.balanceOf(buyer), buyerBefore + 10_000_000); // full principal, no fee
        assertEq(usdc.balanceOf(feeSink), 0);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.REFUNDED));
    }

    // ==================== dispute deadline + timeout refund (2026-12-24) ====================

    function _signDisputeRaise(uint256 pk, bytes32 dealId, address raiser) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(vault.DISPUTE_RAISE_TYPEHASH(), dealId, raiser));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_Dispute_TimeoutRefund_FullRemainder_NoFee_Permissionless() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dt1"), _singleMilestone(10_000_000));
        uint256 buyerBefore = usdc.balanceOf(buyer);

        vm.prank(buyer);
        vault.raiseDispute(dealId);

        // The deadline is recorded at raise time: now + 14 days.
        assertEq(vault.disputeDeadlines(dealId), block.timestamp + 14 days);

        // Before the deadline the freeze still holds for refunds.
        vm.expectRevert(bytes("DISPUTE_NOT_TIMED_OUT"));
        vault.refund(dealId);

        // Past the deadline, owner resolution is closed...
        vm.warp(block.timestamp + 14 days + 1);
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("DISPUTE_TIMED_OUT"));
        vault.resolveDispute(dealId, true);

        // ...and ANYONE can trigger the timeout refund: full amount
        // still held back to the buyer, NO dispute fee.
        vm.prank(other);
        vault.refund(dealId);
        assertEq(usdc.balanceOf(buyer), buyerBefore + 10_000_000);
        assertEq(usdc.balanceOf(feeSink), 0);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.REFUNDED));
    }

    function test_Dispute_TimeoutRefund_AfterPartialMilestone_RemainderOnly() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dt2"), _milestones(4_000_000, 6_000_000));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        uint256 buyerBefore = usdc.balanceOf(buyer);
        uint256 sinkBefore = usdc.balanceOf(feeSink);

        vm.prank(provider);
        vault.raiseDispute(dealId);
        vm.warp(block.timestamp + 14 days + 1);
        vault.refund(dealId);

        assertEq(usdc.balanceOf(buyer), buyerBefore + 6_000_000); // remainder only
        assertEq(usdc.balanceOf(feeSink), sinkBefore); // no dispute fee on a timeout
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.REFUNDED));
    }

    function test_Dispute_RaiseWithSig_RelayerSubmitsPartySignature() public {
        bytes32 dealId = _fund(10_000_000, bytes32("ds1"), _singleMilestone(10_000_000));

        // The relayer (neither party) submits the buyer's signed raise.
        bytes memory sig = _signDisputeRaise(buyerPk, dealId, buyer);
        vm.prank(relayerOwner);
        vault.raiseDisputeWithSig(dealId, buyer, sig);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.DISPUTED));
        assertEq(vault.disputeDeadlines(dealId), block.timestamp + 14 days);

        bytes32 dealId2 = _fund(10_000_000, bytes32("ds2"), _singleMilestone(10_000_000));

        // A genuine signature from a NON-party naming themselves raiser:
        // signature verifies, party check rejects.
        address stranger = vm.addr(otherPk);
        bytes memory strangerSig = _signDisputeRaise(otherPk, dealId2, stranger);
        vm.expectRevert(bytes("NOT_PARTY"));
        vault.raiseDisputeWithSig(dealId2, stranger, strangerSig);

        // The buyer's signature cannot be replayed naming the provider
        // as raiser — the recovered signer must equal the raiser.
        bytes memory buyerSig = _signDisputeRaise(buyerPk, dealId2, buyer);
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.raiseDisputeWithSig(dealId2, provider, buyerSig);
    }

    // ==================== it44 fixes (2026-12-24) ====================
    // Expiry double-duty: funding deadline and refund deadline are
    // separate; a funded deal always gets MIN_DELIVERY_WINDOW, and
    // releases cannot race the refund once the window opens.
    // ERC-1271: contract wallets can be buyers (and dispute raisers).

    function test_DeliveryWindow_FundedJustBeforeExpiry_RefundBlocked_ReleaseWorks() public {
        uint64 expiry = uint64(block.timestamp + 100);
        UniversalEscrowVault.DealIntent memory intent =
            _intent(10_000_000, expiry, bytes32("win1"), _singleMilestone(10_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(expiry - 1); // funded at the last second
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        assertEq(vault.refundOpensAt(dealId), uint64(expiry - 1) + vault.MIN_DELIVERY_WINDOW());

        // Past the intent expiry but inside the delivery window: refund
        // is still closed...
        vm.warp(expiry + 1);
        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);

        // ...and the milestone release is still open.
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 9_800_000); // 2% held fee
    }

    function test_DeliveryWindow_AfterWindowOpens_ReleasesRevert_RefundSucceeds() public {
        uint64 expiry = uint64(block.timestamp + 100);
        bytes32 dealId = _fund(10_000_000, bytes32("win2"), _singleMilestone(10_000_000), expiry);

        vm.warp(block.timestamp + vault.MIN_DELIVERY_WINDOW() + 1);

        // Neither release path can race the refund anymore.
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.releaseMilestone(dealId, 0);

        address[] memory recipients = new address[](1);
        recipients[0] = provider;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 10_000_000;
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.releaseSplit(dealId, recipients, amounts);

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vault.refund(dealId);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + 10_000_000);
    }

    function test_DeliveryWindow_LongExpiry_RefundFollowsWindow_NotExpiry() public {
        // Round 2 (2026-12-25): expiry is only the funding deadline
        // now — it no longer extends the refund wait. With
        // deliveryWindow = 0 the refund opens at fundedAt +
        // MIN_DELIVERY_WINDOW despite the day-long expiry.
        uint64 expiry = uint64(block.timestamp + 1 days);
        uint64 fundedAt = uint64(block.timestamp);
        bytes32 dealId = _fund(10_000_000, bytes32("win3"), _singleMilestone(10_000_000), expiry);
        assertEq(vault.refundOpensAt(dealId), fundedAt + vault.MIN_DELIVERY_WINDOW());

        vm.warp(fundedAt + vault.MIN_DELIVERY_WINDOW() + 1);
        vault.refund(dealId); // succeeds despite the intent being unexpired
    }

    function test_ERC1271_ContractWallet_CanFund() public {
        uint256 walletOwnerPk = 0xCAFE1;
        MockERC1271Wallet wallet = new MockERC1271Wallet(vm.addr(walletOwnerPk));
        address walletAddr = address(wallet);

        uint256 amount = 10_000_000;
        usdc.mint(walletAddr, amount);
        vm.prank(walletAddr);
        usdc.approve(address(vault), type(uint256).max);

        UniversalEscrowVault.DealIntent memory intent = UniversalEscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271a"),
            expiry: uint64(block.timestamp + 1 days),
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: bytes32(0),
            milestones: _singleMilestone(amount),
            referrer: address(0),
            deliveryWindow: 0
        });
        bytes memory sig = _sign(walletOwnerPk, intent);

        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);
        assertEq(usdc.balanceOf(address(vault)), amount);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.HELD));

        // Wrong key: the wallet itself rejects the signature.
        UniversalEscrowVault.DealIntent memory intent2 = UniversalEscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271b"),
            expiry: uint64(block.timestamp + 1 days),
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: bytes32(0),
            milestones: _singleMilestone(amount),
            referrer: address(0),
            deliveryWindow: 0
        });
        bytes memory badSig = _sign(otherPk, intent2);
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(intent2, badSig);
    }

    function test_ERC1271_ContractWallet_CanRaiseDisputeWithSig() public {
        uint256 walletOwnerPk = 0xCAFE1;
        MockERC1271Wallet wallet = new MockERC1271Wallet(vm.addr(walletOwnerPk));
        address walletAddr = address(wallet);

        uint256 amount = 10_000_000;
        usdc.mint(walletAddr, amount);
        vm.prank(walletAddr);
        usdc.approve(address(vault), type(uint256).max);

        UniversalEscrowVault.DealIntent memory intent = UniversalEscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271c"),
            expiry: uint64(block.timestamp + 1 days),
            taskType: TASK_DATA_LABELING,
            schemaHash: SCHEMA_V1,
            parentDealId: bytes32(0),
            milestones: _singleMilestone(amount),
            referrer: address(0),
            deliveryWindow: 0
        });
        vault.fund(intent, _sign(walletOwnerPk, intent));
        bytes32 dealId = vault.deriveDealId(intent);

        // The relayer submits the wallet-buyer's signed dispute raise;
        // the vault validates it via the wallet's ERC-1271 hook.
        bytes memory raiseSig = _signDisputeRaise(walletOwnerPk, dealId, walletAddr);
        vm.prank(relayerOwner);
        vault.raiseDisputeWithSig(dealId, walletAddr, raiseSig);
        assertEq(uint256(_status(dealId)), uint256(UniversalEscrowVault.Status.DISPUTED));
    }

    // ==================== Ownable2Step (2026-12-24) ====================

    function test_Ownership_TwoStepTransfer() public {
        address newOwner = address(0xCAFE);

        vm.prank(relayerOwner);
        vault.transferOwnership(newOwner);
        assertEq(vault.owner(), relayerOwner); // unchanged until accepted
        assertEq(vault.pendingOwner(), newOwner);

        // A stranger cannot accept someone else's nomination.
        vm.prank(other);
        vm.expectRevert();
        vault.acceptOwnership();

        vm.prank(newOwner);
        vault.acceptOwnership();
        assertEq(vault.owner(), newOwner);
        assertEq(vault.pendingOwner(), address(0));
    }

    // ==================== it44 round 2 (2026-12-25) ====================
    // Cancel: a buyer-only, pre-funding kill switch for ONE intent.
    // Signed delivery window: counted from funding; expiry is only the
    // funding deadline. Both flagged by it44 against this contract.

    function _intentWindow(uint256 amount, uint64 expiry, bytes32 nonce, uint256[] memory milestones, uint64 window)
        internal view returns (UniversalEscrowVault.DealIntent memory)
    {
        UniversalEscrowVault.DealIntent memory intent = _intent(amount, expiry, nonce, milestones);
        intent.deliveryWindow = window;
        return intent;
    }

    function test_Cancel_BlocksFund_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(10_000_000, uint64(block.timestamp + 1 days), bytes32("cx1"), _singleMilestone(10_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.prank(buyer);
        vault.cancelIntent(intent);
        assertTrue(vault.cancelledIntents(vault.deriveDealId(intent)));

        vm.expectRevert(bytes("INTENT_CANCELLED"));
        vault.fund(intent, sig);
    }

    function test_Cancel_NonBuyerReverts_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(10_000_000, uint64(block.timestamp + 1 days), bytes32("cx2"), _singleMilestone(10_000_000));

        vm.prank(other);
        vm.expectRevert(bytes("NOT_BUYER"));
        vault.cancelIntent(intent);

        vm.prank(provider);
        vm.expectRevert(bytes("NOT_BUYER"));
        vault.cancelIntent(intent);
    }

    function test_Cancel_AfterFunding_Reverts_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(10_000_000, uint64(block.timestamp + 1 days), bytes32("cx3"), _singleMilestone(10_000_000));
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);

        vm.prank(buyer);
        vm.expectRevert(bytes("DEAL_EXISTS"));
        vault.cancelIntent(intent);
    }

    function test_Cancel_LeavesOtherIntentsFundable_V2() public {
        // Same allowance blast-radius point as v1: cancelling one
        // intent leaves the buyer's other intents fundable.
        UniversalEscrowVault.DealIntent memory doomed =
            _intent(10_000_000, uint64(block.timestamp + 1 days), bytes32("cx4a"), _singleMilestone(10_000_000));
        UniversalEscrowVault.DealIntent memory keeper =
            _intent(12_000_000, uint64(block.timestamp + 1 days), bytes32("cx4b"), _singleMilestone(12_000_000));
        bytes memory doomedSig = _sign(buyerPk, doomed);
        bytes memory keeperSig = _sign(buyerPk, keeper);

        vm.prank(buyer);
        vault.cancelIntent(doomed);

        vm.expectRevert(bytes("INTENT_CANCELLED"));
        vault.fund(doomed, doomedSig);

        vault.fund(keeper, keeperSig);
        assertEq(usdc.balanceOf(address(vault)), 12_000_000);
    }

    function test_DeliveryWindow_ThirdPartyFundsNearExpiry_GetsFullSignedWindow_V2() public {
        // it44's scenario on the universal vault: 24h expiry, 24h
        // signed delivery window, third party funds at the last
        // second — refund must open 24h after FUNDING, not 1h.
        uint64 expiry = uint64(block.timestamp + 24 hours);
        UniversalEscrowVault.DealIntent memory intent =
            _intentWindow(10_000_000, expiry, bytes32("win24"), _singleMilestone(10_000_000), 24 hours);
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(expiry - 10);
        uint64 fundedAt = uint64(block.timestamp);
        vm.prank(other); // permissionless fund
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        assertEq(vault.refundOpensAt(dealId), fundedAt + 24 hours);

        // One hour in: refund still closed, milestone release still open.
        vm.warp(fundedAt + 1 hours);
        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);
        assertEq(usdc.balanceOf(provider), 9_800_000); // 2% held fee
    }

    function test_DeliveryWindow_RefundAfterFullSignedWindow_V2() public {
        uint64 expiry = uint64(block.timestamp + 24 hours);
        UniversalEscrowVault.DealIntent memory intent =
            _intentWindow(10_000_000, expiry, bytes32("win24b"), _singleMilestone(10_000_000), 24 hours);
        bytes memory sig = _sign(buyerPk, intent);

        uint64 fundedAt = uint64(block.timestamp);
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        vm.warp(fundedAt + 24 hours + 1);
        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vault.refund(dealId);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + 10_000_000);
    }

    function test_DeliveryWindow_BelowMin_FloorsAtMinDeliveryWindow_V2() public {
        UniversalEscrowVault.DealIntent memory intent = _intentWindow(
            10_000_000, uint64(block.timestamp + 1 days), bytes32("winfloor"), _singleMilestone(10_000_000), 10 minutes
        );
        bytes memory sig = _sign(buyerPk, intent);

        uint64 fundedAt = uint64(block.timestamp);
        vault.fund(intent, sig);
        assertEq(vault.refundOpensAt(vault.deriveDealId(intent)), fundedAt + vault.MIN_DELIVERY_WINDOW());
    }

    function test_DeliveryWindow_TamperedWindow_InvalidSignature_V2() public {
        UniversalEscrowVault.DealIntent memory intent = _intentWindow(
            10_000_000, uint64(block.timestamp + 1 days), bytes32("winbind"), _singleMilestone(10_000_000), 24 hours
        );
        bytes memory sig = _sign(buyerPk, intent);

        intent.deliveryWindow = 0;
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(intent, sig);
    }

    // ==================== audit sweep (2026-12-25) ====================

    function test_Dispute_ResolveToProvider_DustRemainder_REGRESSION() public {
        // REGRESSION (audit sweep 2026-12-25): resolving a dispute in
        // the provider's favor on a DUST remainder reverted with an
        // arithmetic underflow. On a 5_000-atomic remainder the normal
        // held fee is minimum-capped at the whole remainder (net = 0),
        // and resolveDispute then subtracted the 50-atomic dispute fee
        // from that zero net. fee + dispute fee must never exceed the
        // remainder (that would also overdraw other deals' principal);
        // the dispute fee is now capped at the provider's net.
        uint256 amount = 5_000;
        UniversalEscrowVault.DealIntent memory intent =
            _intent(amount, uint64(block.timestamp + 1 days), bytes32("dust1"), _singleMilestone(amount));
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        vm.prank(buyer);
        vault.raiseDispute(dealId);

        vm.prank(relayerOwner);
        vault.resolveDispute(dealId, true); // must NOT revert

        assertEq(usdc.balanceOf(feeSink), amount); // whole remainder is the (capped) fee take
        assertEq(usdc.balanceOf(provider), 0);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_Audit_AllowanceRevokedBetweenSignAndFund_Reverts_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("rev1"), _singleMilestone(5_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.prank(buyer);
        usdc.approve(address(vault), 0);

        vm.expectRevert();
        vault.fund(intent, sig);
    }

    function test_Audit_FundRevertsOnExpiredIntent_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(5_000_000, uint64(block.timestamp), bytes32("exp2"), _singleMilestone(5_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(block.timestamp + 1);
        vm.expectRevert(bytes("EXPIRED"));
        vault.fund(intent, sig);
    }

    function test_Dispute_ResolveAfterDeadline_Reverts() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dlate"), _singleMilestone(10_000_000), uint64(block.timestamp + 1 days));
        vm.prank(buyer);
        vault.raiseDispute(dealId);

        vm.warp(block.timestamp + vault.DISPUTE_TIMEOUT() + 1);
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("DISPUTE_TIMED_OUT"));
        vault.resolveDispute(dealId, true);
    }

    function test_Dispute_RaiseOnSettledDeal_Reverts() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dset"), _singleMilestone(10_000_000), uint64(block.timestamp + 1 days));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0); // settles the single-milestone deal

        vm.prank(buyer);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.raiseDispute(dealId);
    }

    function test_Dispute_ReleasesBlockedWhileDisputed() public {
        uint256[] memory ms = new uint256[](2);
        ms[0] = 5_000_000;
        ms[1] = 5_000_000;
        UniversalEscrowVault.DealIntent memory intent =
            _intent(10_000_000, uint64(block.timestamp + 1 days), bytes32("dblock"), ms);
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        vm.prank(provider);
        vault.raiseDispute(dealId);

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.releaseMilestone(dealId, 0);

        address[] memory recipients = new address[](1);
        recipients[0] = provider;
        uint256[] memory bps = new uint256[](1);
        bps[0] = 10_000;
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.releaseSplit(dealId, recipients, bps);
    }

    function test_Dispute_RefundBeforeDeadline_Reverts() public {
        bytes32 dealId = _fund(10_000_000, bytes32("dearly"), _singleMilestone(10_000_000), uint64(block.timestamp + 100));
        vm.prank(buyer);
        vault.raiseDispute(dealId);

        // Past refundOpensAt but inside the dispute window: the plain
        // refund path must stay closed until the dispute times out.
        vm.warp(block.timestamp + vault.MIN_DELIVERY_WINDOW() + 1);
        vm.expectRevert(bytes("DISPUTE_NOT_TIMED_OUT"));
        vault.refund(dealId);
    }

    function test_Split_AfterSettled_Reverts() public {
        bytes32 dealId = _fund(10_000_000, bytes32("splitset"), _singleMilestone(10_000_000), uint64(block.timestamp + 1 days));
        vm.prank(relayerOwner);
        vault.releaseMilestone(dealId, 0);

        address[] memory recipients = new address[](1);
        recipients[0] = provider;
        uint256[] memory bps = new uint256[](1);
        bps[0] = 10_000;
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.releaseSplit(dealId, recipients, bps);
    }

    function test_Cancel_WhilePaused_StillWorks_V2() public {
        UniversalEscrowVault.DealIntent memory intent =
            _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("cxp2"), _singleMilestone(5_000_000));
        bytes memory sig = _sign(buyerPk, intent);

        vm.prank(relayerOwner);
        vault.pause();

        vm.prank(buyer);
        vault.cancelIntent(intent);

        vm.prank(relayerOwner);
        vault.unpause();
        vm.expectRevert(bytes("INTENT_CANCELLED"));
        vault.fund(intent, sig);
    }

    function testFuzz_Audit_DeliveryWindow_RefundOpensAt_V2(uint64 window, uint64 fundDelay) public {
        window = uint64(bound(window, 0, 30 days));
        fundDelay = uint64(bound(fundDelay, 0, 1 days));
        uint64 expiry = uint64(block.timestamp + 2 days);

        UniversalEscrowVault.DealIntent memory intent = _intentWindow(
            10_000_000, expiry, keccak256(abi.encodePacked("wf2", window, fundDelay)), _singleMilestone(10_000_000), window
        );
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(block.timestamp + fundDelay);
        uint64 fundedAt = uint64(block.timestamp);
        vault.fund(intent, sig);

        uint64 expectedWindow = window > vault.MIN_DELIVERY_WINDOW() ? window : vault.MIN_DELIVERY_WINDOW();
        assertEq(vault.refundOpensAt(vault.deriveDealId(intent)), fundedAt + expectedWindow);
    }

    function testFuzz_Audit_FeeBounds_V2(uint256 amount, uint256 tierAmount, bool held) public view {
        amount = bound(amount, 1, 1_000_000_000_000_000);
        tierAmount = bound(tierAmount, 1, 1_000_000_000_000_000);
        // Fresh buyer: zero cumulative volume, not premium, no referrer —
        // quoteFee must reduce to the documented base schedule.
        (uint256 fee, uint256 net, , , uint256 bpsCharged) = vault.quoteFee(buyer, amount, held, false, tierAmount);

        uint256 expectedBps = held
            ? (tierAmount < vault.HELD_TIER_THRESHOLD() ? vault.FEE_BPS_HELD_LOW() : vault.FEE_BPS_HELD_HIGH())
            : vault.FEE_BPS_INSTANT();
        uint256 minFee = held ? vault.MIN_FEE_HELD() : vault.MIN_FEE_INSTANT();
        uint256 expectedFee = (amount * expectedBps) / vault.BPS_DENOM();
        if (expectedFee < minFee) expectedFee = amount < minFee ? amount : minFee;

        assertEq(bpsCharged, expectedBps);
        assertEq(fee, expectedFee);
        assertEq(fee + net, amount);
        assertLe(fee, amount);
    }

    function test_Audit_Invariant_VaultBalanceEqualsOpenRemainders_V2() public {
        uint256 feeSinkBefore = usdc.balanceOf(feeSink);

        // Deal A: 40 USDC single milestone. Deal B: 30 USDC, [10, 20].
        bytes32 aId = _fund(40_000_000, bytes32("invA2"), _singleMilestone(40_000_000), uint64(block.timestamp + 1 days));
        uint256[] memory ms = new uint256[](2);
        ms[0] = 10_000_000;
        ms[1] = 20_000_000;
        UniversalEscrowVault.DealIntent memory b =
            _intent(30_000_000, uint64(block.timestamp + 1 days), bytes32("invB2"), ms);
        vault.fund(b, _sign(buyerPk, b));
        bytes32 bId = vault.deriveDealId(b);
        assertEq(usdc.balanceOf(address(vault)), 70_000_000);

        // Settle A in full (2% of 40 = 800_000 fee); release B milestone 0
        // (tier on B's 30 total: 2% of the 10 slice = 200_000 fee).
        vm.startPrank(relayerOwner);
        vault.releaseMilestone(aId, 0);
        vault.releaseMilestone(bId, 0);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(vault)), 20_000_000); // exactly B's remainder

        // Dispute B, let it time out: the full 20 remainder returns to
        // the buyer with NO fee of any kind.
        vm.prank(provider);
        vault.raiseDispute(bId);
        uint256 buyerBefore = usdc.balanceOf(buyer);
        vm.warp(block.timestamp + vault.DISPUTE_TIMEOUT() + 1);
        vault.refund(bId);

        assertEq(usdc.balanceOf(address(vault)), 0);
        assertEq(usdc.balanceOf(buyer), buyerBefore + 20_000_000);
        assertEq(usdc.balanceOf(feeSink), feeSinkBefore + 800_000 + 200_000);
    }
}
