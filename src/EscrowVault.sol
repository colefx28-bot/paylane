// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

contract EscrowVault is EIP712, Ownable2Step, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    address public immutable feeSink;

    // Fee schedule (decided 2026-12-23, Cole): instant settle 1.5% flat;
    // held escrow 2.0% under 100 USDC, 1.5% at 100 USDC and above.
    // Minimum fee (updated 2026-12-24): 0.001 USDC on the instant path,
    // 0.01 USDC on the held path — never more than the deal amount. The
    // instant minimum dropped because instant settlement is fully
    // automated (no hold window, no release handling), while held deals
    // carry the verification window and dispute surface.
    uint256 public constant FEE_BPS_INSTANT = 150;       // 1.5% instant, flat
    uint256 public constant FEE_BPS_HELD_LOW = 200;      // 2.0% held, < 100 USDC
    uint256 public constant FEE_BPS_HELD_HIGH = 150;     // 1.5% held, >= 100 USDC
    uint256 public constant HELD_TIER_THRESHOLD = 100_000_000; // 100 USDC (6 decimals)
    uint256 public constant MIN_FEE_INSTANT = 1_000;     // 0.001 USDC (atomic)
    uint256 public constant MIN_FEE_HELD = 10_000;       // 0.01 USDC (atomic)
    // Backwards-compatible alias: the held minimum (the larger of the two).
    uint256 public constant MIN_FEE = MIN_FEE_HELD;
    uint256 public constant BPS_DENOM = 10_000;

    // Settlement modes, bound into the signed DealIntent (see below).
    uint8 public constant MODE_INSTANT = 0; // fundAndSettle
    uint8 public constant MODE_HELD = 1;    // fund (held escrow)

    // Minimum delivery window for a funded held deal, measured from the
    // FUNDING time (see refundOpensAt). One hour: long enough that a
    // provider who was funded at the last second still has a real window
    // to deliver, short enough that buyer funds are never stranded.
    uint64 public constant MIN_DELIVERY_WINDOW = 1 hours;

    // SECURITY FIXES (2026-12-24, external review by it44 on the public
    // repo — all three verified against the pre-fix code before fixing):
    //
    // 1. MODE CONFUSION. fund() and fundAndSettle() used to verify the
    //    SAME DealIntent signature, and the signed struct carried no
    //    settlement mode — so a signature a buyer made for HELD escrow
    //    could be settled INSTANTLY by anyone holding it (including from
    //    the calldata of a reverted fund() call). The intent now carries
    //    `mode`, the typehash binds it, deriveDealId binds it, and each
    //    entry point requires its own mode: a signature for one path is
    //    invalid on the other, in both directions.
    //    WORKER/SDK IMPACT: the signed struct changed (6 fields), so the
    //    worker, both SDKs and the MCP spec must sign the new shape —
    //    see worker/src/utils/dealIntent.ts (DEAL_INTENT_TYPES).
    //
    // 2. EXPIRY DOUBLE-DUTY. `expiry` used to be BOTH the signature/
    //    funding deadline AND the refund deadline: a deal funded one
    //    second before expiry left the provider a ~zero delivery window,
    //    and release() stayed callable after expiry, racing refund().
    //    The deadlines are now separate: `expiry` is ONLY the signature/
    //    funding deadline. At fund time the deal records refundOpensAt =
    //    max(intent.expiry, fundedAt + MIN_DELIVERY_WINDOW). release()
    //    is valid while block.timestamp <= refundOpensAt; refund() is
    //    valid only after it. The two windows are disjoint by
    //    construction, so exactly one outcome is ever available at any
    //    moment — no race.
    //
    // 3. ERC-1271. Buyer signatures were checked with raw ECDSA.recover,
    //    so a smart-contract wallet could never be a buyer. Verification
    //    now goes through OpenZeppelin SignatureChecker, which accepts
    //    ECDSA for EOAs and ERC-1271 for contract wallets.
    bytes32 public constant DEAL_INTENT_TYPEHASH = keccak256(
        "DealIntent(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,uint8 mode)"
    );

    enum Status { NONE, HELD, SETTLED, REFUNDED }

    struct Deal {
        address buyer;
        address provider;
        uint256 amount;
        uint64 expiry;
        Status status;
    }

    struct DealIntent {
        address buyer;
        address provider;
        uint256 amount;
        bytes32 nonce;
        uint64 expiry;
        uint8 mode; // MODE_INSTANT or MODE_HELD — signed, see fix 1 above
    }

    mapping(bytes32 => Deal) public deals;

    /// @notice When the permissionless refund opens for a held deal:
    ///         max(intent.expiry, fundedAt + MIN_DELIVERY_WINDOW), set at
    ///         fund time. Zero for instant deals (they never hold funds).
    ///         Kept OUT of the Deal struct so the deals() getter layout
    ///         never changes (same pattern as v2's disputeDeadlines).
    mapping(bytes32 => uint64) public refundOpensAt;

    event Funded(bytes32 indexed dealId, address indexed buyer, address indexed provider, uint256 amount);
    event Settled(bytes32 indexed dealId, address indexed buyer, address indexed provider, uint256 amount, uint256 fee);
    event Released(bytes32 indexed dealId, address indexed provider, uint256 netAmount, uint256 fee);
    event Refunded(bytes32 indexed dealId, address indexed buyer, uint256 amount);

    constructor(address _usdc, address _feeSink, address _relayerOwner)
        EIP712("A2AEscrowMonopolyEngine", "6")
        Ownable(_relayerOwner)
    {
        require(_usdc != address(0) && _feeSink != address(0), "INVALID_ADDRESS");
        usdc = IERC20(_usdc);
        feeSink = _feeSink;
    }

    /// @notice Fee for a settlement of `amount`. Instant (fundAndSettle):
    ///         1.5% flat. Held (fund + release): 2.0% under 100 USDC,
    ///         1.5% at 100 USDC and above. Minimum fee: 0.001 USDC on the
    ///         instant path, 0.01 USDC on the held path — capped at the
    ///         amount itself (a deal smaller than the minimum pays its
    ///         full amount as the fee, never more).
    function computeFee(uint256 amount, bool held) public pure returns (uint256 fee, uint256 net) {
        uint256 bps = _baseBps(amount, held);
        uint256 minFee = held ? MIN_FEE_HELD : MIN_FEE_INSTANT;
        fee = (amount * bps) / BPS_DENOM;
        if (fee < minFee) {
            fee = amount < minFee ? amount : minFee;
        }
        net = amount - fee;
    }

    /// @notice Instant fee (backwards-compatible single-arg form).
    function computeFee(uint256 amount) public pure returns (uint256 fee, uint256 net) {
        return computeFee(amount, false);
    }

    function _baseBps(uint256 amount, bool held) internal pure returns (uint256) {
        if (held) {
            return amount < HELD_TIER_THRESHOLD ? FEE_BPS_HELD_LOW : FEE_BPS_HELD_HIGH;
        }
        return FEE_BPS_INSTANT;
    }

    function deriveDealId(DealIntent calldata intent) public pure returns (bytes32) {
        return keccak256(abi.encode(intent.buyer, intent.provider, intent.amount, intent.nonce, intent.expiry, intent.mode));
    }

    /// @dev Verifies a signed intent for ONE settlement path. The mode is
    ///      part of the signed struct, so flipping it invalidates the
    ///      signature; submitting an intent signed for the other path
    ///      (mode intact, signature valid) reverts MODE_MISMATCH. The
    ///      signature is verified first so cross-vault/cross-struct
    ///      signatures keep failing with INVALID_SIGNATURE exactly as
    ///      before. SignatureChecker accepts EOA (ECDSA) and contract
    ///      wallet (ERC-1271) buyers alike.
    function _verifyIntent(DealIntent calldata intent, bytes calldata signature, uint8 expectedMode)
        internal view returns (bytes32 dealId)
    {
        require(intent.buyer != address(0), "ZERO_BUYER");
        require(intent.provider != address(0), "ZERO_PROVIDER");
        require(block.timestamp <= intent.expiry, "EXPIRED");
        require(intent.amount > 0, "ZERO_AMOUNT");

        dealId = deriveDealId(intent);
        require(deals[dealId].status == Status.NONE, "DEAL_EXISTS");

        bytes32 structHash = keccak256(abi.encode(
            DEAL_INTENT_TYPEHASH,
            intent.buyer,
            intent.provider,
            intent.amount,
            intent.nonce,
            intent.expiry,
            intent.mode
        ));

        bytes32 digest = _hashTypedDataV4(structHash);
        require(
            SignatureChecker.isValidSignatureNowCalldata(intent.buyer, digest, signature),
            "INVALID_SIGNATURE"
        );
        require(intent.mode == expectedMode, "MODE_MISMATCH");
    }

    function fundAndSettle(
        DealIntent calldata intent,
        bytes calldata signature
    ) external whenNotPaused nonReentrant returns (bytes32 dealId) {
        dealId = _verifyIntent(intent, signature, MODE_INSTANT);
        (uint256 fee, uint256 net) = computeFee(intent.amount);

        deals[dealId] = Deal({
            buyer: intent.buyer,
            provider: intent.provider,
            amount: intent.amount,
            expiry: intent.expiry,
            status: Status.SETTLED
        });

        usdc.safeTransferFrom(intent.buyer, feeSink, fee);
        usdc.safeTransferFrom(intent.buyer, intent.provider, net);

        emit Settled(dealId, intent.buyer, intent.provider, intent.amount, fee);
    }

    function fund(
        DealIntent calldata intent,
        bytes calldata signature
    ) external whenNotPaused nonReentrant returns (bytes32 dealId) {
        dealId = _verifyIntent(intent, signature, MODE_HELD);

        deals[dealId] = Deal({
            buyer: intent.buyer,
            provider: intent.provider,
            amount: intent.amount,
            expiry: intent.expiry,
            status: Status.HELD
        });

        // Separate the refund deadline from the signature deadline
        // (fix 2): the refund opens at the LATER of the intent's expiry
        // and one MIN_DELIVERY_WINDOW after funding, so a deal funded at
        // the deadline still gives the provider the full window.
        uint64 windowEnd = uint64(block.timestamp) + MIN_DELIVERY_WINDOW;
        refundOpensAt[dealId] = intent.expiry > windowEnd ? intent.expiry : windowEnd;

        usdc.safeTransferFrom(intent.buyer, address(this), intent.amount);

        emit Funded(dealId, intent.buyer, intent.provider, intent.amount);
    }

    function release(bytes32 dealId) external onlyOwner nonReentrant {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.HELD, "NOT_HELD");
        // Once the refund window has opened the deal belongs to the
        // refund path alone — a late release must not race it (fix 2).
        require(block.timestamp <= refundOpensAt[dealId], "REFUND_WINDOW_OPEN");

        deal.status = Status.SETTLED;
        (uint256 fee, uint256 net) = computeFee(deal.amount, true);

        usdc.safeTransfer(feeSink, fee);
        usdc.safeTransfer(deal.provider, net);

        emit Released(dealId, deal.provider, net, fee);
    }

    function refund(bytes32 dealId) external nonReentrant {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.HELD, "NOT_HELD");
        // The refund deadline is refundOpensAt, NOT the intent expiry:
        // expiry is only the signature/funding deadline now (fix 2).
        require(block.timestamp > refundOpensAt[dealId], "NOT_EXPIRED");

        deal.status = Status.REFUNDED;

        usdc.safeTransfer(deal.buyer, deal.amount);

        emit Refunded(dealId, deal.buyer, deal.amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function renounceOwnership() public view override onlyOwner {
        revert("RENOUNCE_DISABLED");
    }

}
