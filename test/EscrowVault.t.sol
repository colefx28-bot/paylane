// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/EscrowVault.sol";
import "../src/mocks/MockUSDC.sol";
import "../src/mocks/MaliciousReentrantToken.sol";
import "../src/mocks/MockERC1271Wallet.sol";

contract EscrowVaultTest is Test {
    EscrowVault vault;
    MockUSDC usdc;

    uint256 buyerPk = 0xB0710;
    uint256 otherPk = 0xBAD;
    address buyer;
    address other;
    address provider = address(0xBEEF);
    address feeSink = address(0xFEE5);
    address relayerOwner = address(0x0517);

    bytes32 constant DEAL_INTENT_TYPEHASH = keccak256(
        "DealIntent(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,uint8 mode)"
    );

    // Mirrors of the vault's mode constants (mode is signed since the
    // 2026-12-24 mode-confusion fix).
    uint8 constant MODE_INSTANT = 0;
    uint8 constant MODE_HELD = 1;

    function setUp() public {
        buyer = vm.addr(buyerPk);
        other = vm.addr(otherPk);

        usdc = new MockUSDC();
        vault = new EscrowVault(address(usdc), feeSink, relayerOwner);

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

    function _structHash(EscrowVault.DealIntent memory intent) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                DEAL_INTENT_TYPEHASH,
                intent.buyer,
                intent.provider,
                intent.amount,
                intent.nonce,
                intent.expiry,
                intent.mode
            )
        );
    }

    function _digest(EscrowVault.DealIntent memory intent) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), _structHash(intent)));
    }

    function _sign(uint256 pk, EscrowVault.DealIntent memory intent) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _digest(intent));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Instant-mode intent (for fundAndSettle). Held deals must use
    ///      _heldIntent — since the mode-confusion fix the mode is part
    ///      of the signature, so an intent only validates on its own path.
    function _intent(uint256 amount, uint64 expiry, bytes32 nonce) internal view returns (EscrowVault.DealIntent memory) {
        return EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: nonce,
            expiry: expiry,
            mode: MODE_INSTANT
        });
    }

    function _heldIntent(uint256 amount, uint64 expiry, bytes32 nonce) internal view returns (EscrowVault.DealIntent memory) {
        return EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: nonce,
            expiry: expiry,
            mode: MODE_HELD
        });
    }

    // ==================== fundAndSettle: instant tier ====================

    function test_FundAndSettle_SplitsFeeCorrectly_SmallDeal() public {
        // 5 USDC instant -> 1.5% flat (schedule decided 2026-12-23)
        uint256 amount = 5_000_000;
        EscrowVault.DealIntent memory intent = _intent(amount, uint64(block.timestamp + 1 hours), bytes32("n1"));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fundAndSettle(intent, sig);

        (uint256 expectedFee, uint256 expectedNet) = vault.computeFee(amount);
        assertEq(expectedFee, 75_000); // 1.5% of 5,000,000
        assertEq(usdc.balanceOf(feeSink), expectedFee);
        assertEq(usdc.balanceOf(provider), expectedNet);
    }

    function test_FundAndSettle_SplitsFeeCorrectly_TenUsdc() public {
        // 10 USDC instant -> still 1.5% flat (no instant tier since 2026-12-23)
        uint256 amount = 10_000_000;
        EscrowVault.DealIntent memory intent = _intent(amount, uint64(block.timestamp + 1 hours), bytes32("n2"));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fundAndSettle(intent, sig);

        (uint256 fee, uint256 net) = vault.computeFee(amount);
        assertEq(fee, 150_000); // 1.5% of 10,000,000
        assertEq(usdc.balanceOf(feeSink), fee);
        assertEq(usdc.balanceOf(provider), net);
    }

    function test_ComputeFee_HeldTierBoundary_OneWeiBelowThreshold() public view {
        (uint256 fee, ) = vault.computeFee(vault.HELD_TIER_THRESHOLD() - 1, true);
        assertEq(fee, ((vault.HELD_TIER_THRESHOLD() - 1) * 200) / 10_000);
    }

    function test_ComputeFee_HeldTierBoundary_ExactlyAtThreshold() public view {
        (uint256 fee, ) = vault.computeFee(vault.HELD_TIER_THRESHOLD(), true);
        assertEq(fee, (vault.HELD_TIER_THRESHOLD() * 150) / 10_000);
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
        // 0.005 USDC held (sub-cent deal): the held minimum is capped at
        // the amount — the fee is the whole 5,000, never more.
        (fee, net) = vault.computeFee(5_000, true);
        assertEq(fee, 5_000);
        assertEq(net, 0);
        // 0.0005 USDC instant: below even the instant minimum -> capped
        // at the amount itself.
        (fee, net) = vault.computeFee(500);
        assertEq(fee, 500);
        assertEq(net, 0);
    }

    function testFuzz_ComputeFee_FeePlusNetAlwaysEqualsAmount(uint256 amount) public view {
        amount = bound(amount, 1, 1_000_000_000_000_000);
        (uint256 fee, uint256 net) = vault.computeFee(amount);
        assertEq(fee + net, amount);
        assertLe(fee, amount);
    }

    function test_FundAndSettle_RevertsOnReplayedDealId() public {
        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("replay"));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fundAndSettle(intent, sig);

        vm.expectRevert(bytes("DEAL_EXISTS"));
        vault.fundAndSettle(intent, sig);
    }

    function test_FundAndSettle_RevertsOnExpiredIntent() public {
        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp), bytes32("exp"));
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(block.timestamp + 1);
        vm.expectRevert(bytes("EXPIRED"));
        vault.fundAndSettle(intent, sig);
    }

    function test_FundAndSettle_RevertsOnWrongSigner() public {
        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("badsig"));
        // Signed by `other`, but intent.buyer is `buyer` -> recovered != intent.buyer
        bytes memory sig = _sign(otherPk, intent);

        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fundAndSettle(intent, sig);
    }

    function test_FundAndSettle_RevertsOnTamperedAmount() public {
        // Sign for 5 USDC, then submit with amount bumped to 50 USDC.
        // Must fail signature check because the signed digest binds amount.
        EscrowVault.DealIntent memory signedIntent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("tamper"));
        bytes memory sig = _sign(buyerPk, signedIntent);

        EscrowVault.DealIntent memory tamperedIntent = signedIntent;
        tamperedIntent.amount = 50_000_000;

        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fundAndSettle(tamperedIntent, sig);
    }

    function test_Constructor_RevertsOnZeroUsdcAddress() public {
        vm.expectRevert(bytes("INVALID_ADDRESS"));
        new EscrowVault(address(0), feeSink, relayerOwner);
    }

    function test_Constructor_RevertsOnZeroFeeSinkAddress() public {
        vm.expectRevert(bytes("INVALID_ADDRESS"));
        new EscrowVault(address(usdc), address(0), relayerOwner);
    }

    function test_FundAndSettle_RevertsOnZeroBuyer() public {
        // Can't get a valid signature for address(0), so this exercises
        // the explicit ZERO_BUYER fast-fail path directly rather than
        // routing through a signature that could never validate for
        // intent.buyer.
        EscrowVault.DealIntent memory intent = EscrowVault.DealIntent({
            buyer: address(0),
            provider: provider,
            amount: 5_000_000,
            nonce: bytes32("zb"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_INSTANT
        });
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert(bytes("ZERO_BUYER"));
        vault.fundAndSettle(intent, sig);
    }

    function test_FundAndSettle_RevertsOnZeroAmount() public {
        EscrowVault.DealIntent memory intent = _intent(0, uint64(block.timestamp + 1 hours), bytes32("za"));
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert(bytes("ZERO_AMOUNT"));
        vault.fundAndSettle(intent, sig);
    }

    function test_FundAndSettle_RevertsOnZeroProvider() public {
        EscrowVault.DealIntent memory intent = EscrowVault.DealIntent({
            buyer: buyer,
            provider: address(0),
            amount: 5_000_000,
            nonce: bytes32("zp"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_INSTANT
        });
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert(bytes("ZERO_PROVIDER"));
        vault.fundAndSettle(intent, sig);
    }

    function test_CrossChainReplay_SignatureInvalidAfterChainIdChange() public {
        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("xchain"));
        bytes memory sig = _sign(buyerPk, intent); // signed against current chainid

        vm.chainId(999999); // simulate replay attempt on a different chain
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fundAndSettle(intent, sig);
    }

    // ==================== fund / release / refund: held tier ====================

    function test_Fund_LocksFullPrincipal_NoFeeTaken() public {
        uint256 amount = 50_000_000; // held tier
        EscrowVault.DealIntent memory intent = _heldIntent(amount, uint64(block.timestamp + 1 days), bytes32("hold1"));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fund(intent, sig);

        assertEq(usdc.balanceOf(address(vault)), amount);
        assertEq(usdc.balanceOf(feeSink), 0);
    }

    function test_Release_OnlyOwnerCanCall() public {
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("hold2"));

        vm.prank(other); // not the relayer owner
        vm.expectRevert();
        vault.release(dealId);
    }

    function test_Release_TransfersFeeAndNetCorrectly() public {
        uint256 amount = 50_000_000;
        bytes32 dealId = _fundHeldDeal(amount, bytes32("hold3"));

        vm.prank(relayerOwner);
        vault.release(dealId);

        // Release charges the HELD schedule: 50 USDC < 100 -> 2.0%.
        (uint256 fee, uint256 net) = vault.computeFee(amount, true);
        assertEq(fee, 1_000_000);
        assertEq(net, 49_000_000);
        assertEq(usdc.balanceOf(feeSink), fee);
        assertEq(usdc.balanceOf(provider), net);
        assertEq(usdc.balanceOf(address(vault)), 0);
    }

    function test_Release_RevertsIfAlreadyReleased() public {
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("hold4"));

        vm.prank(relayerOwner);
        vault.release(dealId);

        vm.prank(relayerOwner);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.release(dealId);
    }

    function test_Refund_RevertsBeforeExpiry() public {
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("hold5"));

        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);
    }

    function test_Refund_ReturnsFullPrincipal_CallableByAnyone() public {
        uint256 amount = 50_000_000;
        uint64 expiry = uint64(block.timestamp + 1 days);
        EscrowVault.DealIntent memory intent = _heldIntent(amount, expiry, bytes32("hold6"));
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        vm.warp(expiry + 1);

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vm.prank(other); // permissionless: arbitrary caller, e.g. cron sweep
        vault.refund(dealId);

        assertEq(usdc.balanceOf(buyer), buyerBalBefore + amount);
    }

    function test_Refund_RevertsAfterAlreadyReleased() public {
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("hold7"));
        vm.prank(relayerOwner);
        vault.release(dealId);

        vm.expectRevert(bytes("NOT_HELD"));
        vault.refund(dealId);
    }

    function test_ReleaseAndRefund_NeverBothSucceed() public {
        // Invariant: exactly one of release/refund can ever succeed per deal.
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("mutex"), expiry);

        vm.prank(relayerOwner);
        vault.release(dealId);

        vm.warp(expiry + 1);
        vm.expectRevert(bytes("NOT_HELD"));
        vault.refund(dealId);
    }

    // ==================== Reentrancy ====================

    function test_Reentrancy_FundAndSettleBlockedAgainstHostileToken() public {
        MaliciousReentrantToken evilToken = new MaliciousReentrantToken();
        EscrowVault evilVault = new EscrowVault(address(evilToken), feeSink, relayerOwner);

        evilToken.mint(buyer, 1_000_000_000);
        vm.prank(buyer);
        evilToken.approve(address(evilVault), type(uint256).max);

        EscrowVault.DealIntent memory intent1 = EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: 5_000_000,
            nonce: bytes32("re1"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_INSTANT
        });
        bytes memory sig1 = _signFor(evilVault, buyerPk, intent1);

        // NOTE: `DealIntent memory intent2 = intent1;` would alias the same
        // memory slot in Solidity (memory-to-memory struct assignment is a
        // reference, not a copy) — mutating intent2.nonce afterward would
        // silently corrupt intent1 too. Building it as a fresh literal
        // instead so the two intents are genuinely independent.
        EscrowVault.DealIntent memory intent2 = EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: 5_000_000,
            nonce: bytes32("re2"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_INSTANT
        });

        bytes memory sig2 = _signFor(evilVault, buyerPk, intent2);

        // Arm the token to attempt a reentrant fundAndSettle call using a
        // DIFFERENT dealId (re2) during the outer call's transferFrom.
        // If ReentrancyGuard is working, this inner call reverts and the
        // outer call still completes normally with only the outer deal settled.
        evilToken.arm(
            address(evilVault),
            abi.encodeWithSelector(EscrowVault.fundAndSettle.selector, intent2, sig2)
        );

        evilVault.fundAndSettle(intent1, sig1);

        // The reentrant deal must NOT have gone through.
        bytes32 dealId2 = evilVault.deriveDealId(intent2);
        (, , , , EscrowVault.Status status2) = evilVault.deals(dealId2);
        assertEq(uint256(status2), uint256(EscrowVault.Status.NONE));

        // The outer deal DID go through exactly once.
        bytes32 dealId1 = evilVault.deriveDealId(intent1);
        (, , , , EscrowVault.Status status1) = evilVault.deals(dealId1);
        assertEq(uint256(status1), uint256(EscrowVault.Status.SETTLED));
    }

    // ==================== Pausable circuit breaker ====================

    function test_Pause_BlocksNewFundAndSettle() public {
        vm.prank(relayerOwner);
        vault.pause();

        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("paused1"));
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert();
        vault.fundAndSettle(intent, sig);
    }

    function test_Pause_BlocksNewFund() public {
        vm.prank(relayerOwner);
        vault.pause();

        EscrowVault.DealIntent memory intent = _heldIntent(50_000_000, uint64(block.timestamp + 1 hours), bytes32("paused2"));
        bytes memory sig = _sign(buyerPk, intent);

        vm.expectRevert();
        vault.fund(intent, sig);
    }

    function test_Pause_DoesNotBlockExistingRelease() public {
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("paused3"));

        vm.prank(relayerOwner);
        vault.pause();

        // release must still work while paused -- funds already in vault
        // are never frozen by the circuit breaker.
        vm.prank(relayerOwner);
        vault.release(dealId);

        (, , , , EscrowVault.Status status) = vault.deals(dealId);
        assertEq(uint256(status), uint256(EscrowVault.Status.SETTLED));
    }

    function test_Pause_DoesNotBlockExistingRefund() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("paused4"), expiry);

        vm.prank(relayerOwner);
        vault.pause();

        vm.warp(expiry + 1);
        vault.refund(dealId); // must still succeed while paused

        (, , , , EscrowVault.Status status) = vault.deals(dealId);
        assertEq(uint256(status), uint256(EscrowVault.Status.REFUNDED));
    }

    function test_Pause_OnlyOwnerCanPauseOrUnpause() public {
        vm.prank(other);
        vm.expectRevert();
        vault.pause();
    }

    function test_Unpause_RestoresNewDealCreation() public {
        vm.startPrank(relayerOwner);
        vault.pause();
        vault.unpause();
        vm.stopPrank();

        EscrowVault.DealIntent memory intent = _intent(5_000_000, uint64(block.timestamp + 1 hours), bytes32("unpaused"));
        bytes memory sig = _sign(buyerPk, intent);

        vault.fundAndSettle(intent, sig); // should not revert
        bytes32 dealId = vault.deriveDealId(intent);
        (, , , , EscrowVault.Status status) = vault.deals(dealId);
        assertEq(uint256(status), uint256(EscrowVault.Status.SETTLED));
    }

    // ==================== Ownership hardening ====================

    function test_RenounceOwnership_AlwaysReverts() public {
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("RENOUNCE_DISABLED"));
        vault.renounceOwnership();
    }

    function test_TransferOwnership_StillWorks_ForRelayerKeyRotation() public {
        address newRelayer = address(0xCAFE);

        // Ownable2Step (since 2026-12-24): transferOwnership only
        // NOMINATES the new owner. The old owner keeps full control
        // until the nominee accepts — a typo'd or dead address can no
        // longer brick the vault mid-rotation.
        vm.prank(relayerOwner);
        vault.transferOwnership(newRelayer);

        assertEq(vault.owner(), relayerOwner);
        assertEq(vault.pendingOwner(), newRelayer);

        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("rotate"));

        // the nominee cannot act before accepting
        vm.prank(newRelayer);
        vm.expectRevert();
        vault.release(dealId);

        // the nominee accepts; ownership flips atomically
        vm.prank(newRelayer);
        vault.acceptOwnership();
        assertEq(vault.owner(), newRelayer);
        assertEq(vault.pendingOwner(), address(0));

        // old owner can no longer release
        vm.prank(relayerOwner);
        vm.expectRevert();
        vault.release(dealId);

        // new owner can
        vm.prank(newRelayer);
        vault.release(dealId);
    }

    // ==================== it44 fixes (2026-12-24) ====================
    // 1. Mode confusion: a signature for one settlement path must be
    //    useless on the other, in both directions.
    // 2. Expiry double-duty: funding deadline and refund deadline are
    //    separate; a funded deal always gets MIN_DELIVERY_WINDOW.
    // 3. ERC-1271: contract wallets can be buyers.

    function test_ModeConfusion_HeldSignature_CannotSettleInstantly() public {
        uint256 amount = 50_000_000;
        EscrowVault.DealIntent memory heldIntent = _heldIntent(amount, uint64(block.timestamp + 1 days), bytes32("mode1"));
        bytes memory sig = _sign(buyerPk, heldIntent);

        // As signed (held mode, valid signature): the instant path
        // refuses it — this is the exact replay the reviewer demonstrated
        // (anyone holding a held-escrow signature could settle instantly).
        vm.expectRevert(bytes("MODE_MISMATCH"));
        vault.fundAndSettle(heldIntent, sig);

        // With the mode flipped to instant, the signature itself breaks:
        // the mode is inside the signed struct hash. (Built as a fresh
        // literal — a memory-to-memory struct assignment would alias
        // heldIntent and corrupt it, the trap noted in the reentrancy
        // test below.)
        EscrowVault.DealIntent memory flipped = EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: bytes32("mode1"),
            expiry: uint64(block.timestamp + 1 days),
            mode: MODE_INSTANT
        });
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fundAndSettle(flipped, sig);

        // The signature still works on the path it was made for.
        vault.fund(heldIntent, sig);
        assertEq(usdc.balanceOf(address(vault)), amount);
    }

    function test_ModeConfusion_InstantSignature_CannotFundHeld() public {
        uint256 amount = 5_000_000;
        EscrowVault.DealIntent memory instantIntent = _intent(amount, uint64(block.timestamp + 1 hours), bytes32("mode2"));
        bytes memory sig = _sign(buyerPk, instantIntent);

        vm.expectRevert(bytes("MODE_MISMATCH"));
        vault.fund(instantIntent, sig);

        EscrowVault.DealIntent memory flipped = EscrowVault.DealIntent({
            buyer: buyer,
            provider: provider,
            amount: amount,
            nonce: bytes32("mode2"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_HELD
        });
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(flipped, sig);

        vault.fundAndSettle(instantIntent, sig);
        assertEq(usdc.balanceOf(provider), 4_925_000); // 5 USDC - 1.5% instant fee
    }

    function test_DeliveryWindow_FundedJustBeforeExpiry_RefundBlocked_ReleaseWorks() public {
        // The reviewer's scenario: fund one second before the intent
        // expiry. Under the old code the refund opened one second later
        // (provider window ~zero) and release raced it.
        uint256 amount = 50_000_000;
        uint64 expiry = uint64(block.timestamp + 100);
        EscrowVault.DealIntent memory intent = _heldIntent(amount, expiry, bytes32("win1"));
        bytes memory sig = _sign(buyerPk, intent);

        vm.warp(expiry - 1); // funded at the last second
        vault.fund(intent, sig);
        bytes32 dealId = vault.deriveDealId(intent);

        // Refund opens at fundedAt + MIN_DELIVERY_WINDOW, not at expiry.
        assertEq(vault.refundOpensAt(dealId), uint64(expiry - 1) + vault.MIN_DELIVERY_WINDOW());

        // Past the intent expiry but inside the delivery window: refund
        // is still closed...
        vm.warp(expiry + 1);
        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);

        // ...and release is still open — exactly one outcome available.
        vm.prank(relayerOwner);
        vault.release(dealId);
        assertEq(usdc.balanceOf(provider), 49_000_000); // held fee schedule
    }

    function test_DeliveryWindow_AfterWindowOpens_ReleaseReverts_RefundSucceeds() public {
        uint256 amount = 50_000_000;
        uint64 expiry = uint64(block.timestamp + 100);
        bytes32 dealId = _fundHeldDeal(amount, bytes32("win2"), expiry);

        // Warp past fundedAt + MIN_DELIVERY_WINDOW (which is past expiry
        // here, since the window is the later of the two).
        vm.warp(block.timestamp + vault.MIN_DELIVERY_WINDOW() + 1);

        // Release can no longer race the refund.
        vm.prank(relayerOwner);
        vm.expectRevert(bytes("REFUND_WINDOW_OPEN"));
        vault.release(dealId);

        uint256 buyerBalBefore = usdc.balanceOf(buyer);
        vault.refund(dealId);
        assertEq(usdc.balanceOf(buyer), buyerBalBefore + amount);
    }

    function test_DeliveryWindow_LongExpiry_RefundStillWaitsForExpiry() public {
        // When the intent expiry is LATER than fundedAt + window, the
        // expiry governs: the window is a floor, not a cap.
        uint64 expiry = uint64(block.timestamp + 1 days);
        bytes32 dealId = _fundHeldDeal(50_000_000, bytes32("win3"), expiry);
        assertEq(vault.refundOpensAt(dealId), expiry);

        vm.warp(block.timestamp + vault.MIN_DELIVERY_WINDOW() + 1);
        vm.expectRevert(bytes("NOT_EXPIRED"));
        vault.refund(dealId);
    }

    function test_ERC1271_ContractWallet_CanFundHeldDeal() public {
        uint256 walletOwnerPk = 0xCAFE1;
        MockERC1271Wallet wallet = new MockERC1271Wallet(vm.addr(walletOwnerPk));
        address walletAddr = address(wallet);

        uint256 amount = 50_000_000;
        usdc.mint(walletAddr, amount);
        vm.prank(walletAddr);
        usdc.approve(address(vault), type(uint256).max);

        EscrowVault.DealIntent memory intent = EscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271a"),
            expiry: uint64(block.timestamp + 1 days),
            mode: MODE_HELD
        });
        // The wallet's owner key signs; the vault asks the WALLET
        // (ERC-1271) whether the signature is valid.
        bytes memory sig = _sign(walletOwnerPk, intent);

        vault.fund(intent, sig);
        assertEq(usdc.balanceOf(address(vault)), amount);

        // A signature from the wrong key is rejected by the wallet.
        EscrowVault.DealIntent memory intent2 = EscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271b"),
            expiry: uint64(block.timestamp + 1 days),
            mode: MODE_HELD
        });
        bytes memory badSig = _sign(otherPk, intent2);
        vm.expectRevert(bytes("INVALID_SIGNATURE"));
        vault.fund(intent2, badSig);
    }

    function test_ERC1271_ContractWallet_CanSettleInstantly() public {
        uint256 walletOwnerPk = 0xCAFE1;
        MockERC1271Wallet wallet = new MockERC1271Wallet(vm.addr(walletOwnerPk));
        address walletAddr = address(wallet);

        uint256 amount = 5_000_000;
        usdc.mint(walletAddr, amount);
        vm.prank(walletAddr);
        usdc.approve(address(vault), type(uint256).max);

        EscrowVault.DealIntent memory intent = EscrowVault.DealIntent({
            buyer: walletAddr,
            provider: provider,
            amount: amount,
            nonce: bytes32("erc1271c"),
            expiry: uint64(block.timestamp + 1 hours),
            mode: MODE_INSTANT
        });
        bytes memory sig = _sign(walletOwnerPk, intent);

        vault.fundAndSettle(intent, sig);
        assertEq(usdc.balanceOf(provider), 4_925_000);
        assertEq(usdc.balanceOf(feeSink), 75_000);
    }

    // ==================== helpers ====================

    function _fundHeldDeal(uint256 amount, bytes32 nonce) internal returns (bytes32 dealId) {
        return _fundHeldDeal(amount, nonce, uint64(block.timestamp + 1 days));
    }

    function _fundHeldDeal(uint256 amount, bytes32 nonce, uint64 expiry) internal returns (bytes32 dealId) {
        EscrowVault.DealIntent memory intent = _heldIntent(amount, expiry, nonce);
        bytes memory sig = _sign(buyerPk, intent);
        vault.fund(intent, sig);
        return vault.deriveDealId(intent);
    }

    // Same signing logic but parameterized on an arbitrary vault instance,
    // needed for the reentrancy test which deploys a second vault wired to
    // the malicious token.
    function _signFor(EscrowVault v, uint256 pk, EscrowVault.DealIntent memory intent) internal view returns (bytes memory) {
        bytes32 domainSep = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("A2AEscrowMonopolyEngine")),
                keccak256(bytes("6")),
                block.chainid,
                address(v)
            )
        );
        bytes32 structHash = _structHash(intent);
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
        (uint8 vSig, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, vSig);
    }
}
