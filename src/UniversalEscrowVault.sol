// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

/// @title UniversalEscrowVault — Paylane v2: the one escrow for all agents
/// @notice Universal deal escrow for ANY agent and ANY task type. Same trust
///         model as v1 (EscrowVault.sol), extended with:
///           - taskType / schemaHash on every deal (any task, worker-validated
///             deliverable schema)
///           - parentDealId chaining (worker-orchestrated, NOT on-chain payout)
///           - milestone releases (fund once, release per milestone)
///           - split releases (one call, N recipients — the A→B→C primitive)
/// @dev EscrowVault.sol (v1) is left UNTOUCHED. The live Sepolia vault
///      0xe088BF7A912D546fc250c74535E5Ee66d19b8F2d keeps working as-is.
///      This is a SEPARATE contract, deployed separately, with its own
///      verifyingContract in the EIP-712 domain.
///
///      EIP-712 COMPATIBILITY NOTE — READ THIS:
///      The domain name ("A2AEscrowMonopolyEngine") and version ("6") are
///      deliberately KEPT from v1 so intents stay compatible in spirit.
///      BUT the typehash is NEW — "UniversalDealIntent" with the extra
///      fields (taskType, schemaHash, parentDealId, milestones) — so a v1
///      intent can NEVER validate against this contract and a v2 intent can
///      NEVER validate against v1. The struct hash binds every field, and
///      the domain separator binds the verifying contract address, so even
///      a same-named intent signed for v1 fails here with INVALID_SIGNATURE.
///      v1 and v2 intents are mutually unintelligible by construction.
///
///      INTENT VERSIONING (v2.1) — READ THIS:
///      The typehash below is now "UniversalDealIntentV2": it adds the
///      `referrer` field (20% fee-share, see MONETIZATION). Signatures made
///      for the earlier universal build ("UniversalDealIntent", no referrer)
///      do NOT validate here — different typehash => different struct hash
///      => INVALID_SIGNATURE. That is deliberate: the referrer changes who
///      gets paid, so an old signature must never be replayable onto a deal
///      with a referrer attached (or vice versa). This is acceptable
///      pre-deploy: the universal vault has NEVER been deployed anywhere,
///      so no live deal and no live signature exists to break. The worker
///      must sign the V2 struct from now on.
///
///      INTENT VERSIONING (v2.2) — READ THIS:
///      The typehash is now "UniversalDealIntentV3": it appends the
///      signed `deliveryWindow` (seconds, counted from funding — see
///      the round-2 note under SECURITY FIXES). Same rule as the V2
///      bump: signatures for "UniversalDealIntentV2" do NOT validate
///      here. Acceptable pre-deploy for the same reason: the universal
///      vault has NEVER been deployed, so no live signature exists to
///      break. The worker must sign the V3 struct from now on.
///
///      MONETIZATION (v2.1):
///      - HELD vs INSTANT fees (schedule decided 2026-12-23, Cole).
///        Instant (computeFee(amount)): 150 bps flat. Held (milestones /
///        splits / dispute releases): 200 bps < 100 USDC, 150 bps
///        >= 100 USDC — the verification window + release handling costs
///        more. Minimum fee (updated 2026-12-24): 0.001 USDC on the
///        instant path (MIN_FEE_INSTANT), 0.01 USDC on the held path
///        (MIN_FEE_HELD), capped at the amount being settled; premium
///        buyers still pay 0.
///        computeFee(amount, held) is the base schedule; feeBpsFor()
///        adds the buyer's volume discount and premium status on top.
///      - VOLUME TIERS (per buyer, on-chain). Lifetime SETTLED volume only
///        (credited on release, never at fund time): >= 10,000 USDC settled
///        => -50 bps; >= 100,000 USDC settled => -100 bps; fee floored at
///        25 bps, never zero via volume alone. feeBpsFor() is the exact
///        bps that will be charged; quoteFee() is the full quote.
///      - PREMIUM. premiumAgents flag (owner-only setPremiumAgent).
///        Premium buyers pay 0 on-chain fee, checked at SETTLEMENT time.
///        The flat monthly fee is collected OFF-CHAIN by the worker/
///        business — there are deliberately NO on-chain subscription
///        payments here: no recurring pull, no expiry bookkeeping, no
///        price oracle. If off-chain billing lapses, the owner flips the
///        flag off and fees resume.
///      - REFERRALS. One referrer per deal (DealIntent.referrer), 20% of
///        the fee to the referrer, 80% to feeSink; zero / buyer / provider
///        referrer => the whole fee goes to feeSink. No multi-tier
///        referral chains — one referrer only. Dispute fees are never
///        shared with the referrer. Paid out + reported via the FeeSplit
///        event (emitted on every settlement, so MilestoneReleased /
///        SplitReleased signatures never change).
///      - DISPUTE FEE. 100 bps on the amount still held, ONLY when a
///        dispute is raised and resolved — never on normal deals. Normal
///        refund() after expiry is still FREE and full-principal.
//
///      AUDIT GAPS — WHAT IS *NOT* PROVEN HERE:
///      - NO EXTERNAL AUDIT. This contract has only Foundry unit tests.
///        Do not put mainnet funds in it until it is independently audited.
///      - OWNER / RELAYER IS A SINGLE KEY. The relayer (owner) is the only
///        account that can call releaseMilestone / releaseSplit. If that key
///        is lost or compromised, held deals can ONLY be refunded after
///        expiry (permissionless refund) — there is no recovery path, no
///        multisig, and no timelock. Key rotation via transferOwnership is
///        the only mitigation, and it must happen BEFORE the key is lost.
///      - MILESTONE AMOUNTS ARE DECLARED BY THE BUYER. The contract checks
///        only that milestones sum to the funded amount. It does NOT check
///        that any work was done. The off-chain worker MUST validate the
///        deliverable against schemaHash BEFORE calling releaseMilestone —
///        a release call is final and irreversible.
///      - SCHEMA VALIDATION IS OFF-CHAIN ONLY. schemaHash is recorded and
///        emitted, never checked on-chain. A worker that releases without
///        validating defeats the whole point of the hash.
///      - PARENT CHAINING IS WORKER-ORCHESTRATED. parentDealId is recorded
///        and emitted (DealChained) but the contract NEVER auto-pays a
///        parent deal. If the worker dies mid-chain, downstream agents are
///        paid only if the worker (or owner) explicitly calls releaseSplit.
///      - FEE TIER IS ON THE DEAL TOTAL (decided 2026-11-10, pre-deploy).
///        The tier (low vs high bps) is picked from the DEAL TOTAL, never
///        from a milestone slice or a dispute remainder: splitting a large
///        deal into sub-100-USDC milestones must not push it onto the small-
///        deal rate. The fee AMOUNT is still computed on the amount actually
///        settled (the slice / the remainder). This was a one-test change:
///        the old per-slice rule was pinned by exactly one test
///        (test_Milestone_HappyPath_LowTier_FeePerSlice), rewritten to the
///        new rule; every other fee test passed unchanged. Safe to change
///        now only because the v2 vault has NEVER been deployed — no live
///        deal exists to migrate. v1 is unaffected (no milestones).
///      - USDC ONLY. No multi-token support. A non-USDC token address at
///        deploy time is a footgun; deploy args must be checked.
///      - DISPUTES ARE OWNER-ARBITRATED. raiseDispute() freezes a HELD
///        deal (buyer or provider, once) and starts a 14-day resolution
///        deadline (DISPUTE_TIMEOUT); resolveDispute() (owner only) ends
///        it before the deadline. The owner is a single key and the
///        arbiter — the same trust assumption as release. A resolved
///        dispute costs 100 bps on the amount still held, paid to
///        feeSink, win or lose; the normal fee still applies on a
///        release-to-provider, the referrer gets nothing on a disputed
///        deal, and a normal refund after expiry stays free and
///        full-principal. A DISPUTED deal cannot be released or split
///        until the owner resolves it. If the owner does NOT resolve
///        before the deadline, resolution closes (resolveDispute
///        reverts DISPUTE_TIMED_OUT) and the freeze lifts: refund()
///        then returns the full amount still held to the buyer with NO
///        dispute fee — no arbitration happened, so none is charged.
///        Parties can also raise through the relayer with an EIP-712
///        signature (raiseDisputeWithSig); the party check is identical.
///
///      SECURITY FIXES (2026-12-24, external review by it44):
///      - EXPIRY DOUBLE-DUTY (also fixed in v1). `expiry` used to be
///        BOTH the signature/funding deadline AND the refund deadline,
///        and milestone/split releases stayed callable after it —
///        racing refund(). The deadlines are now separate: `expiry` is
///        ONLY the signature/funding deadline. At fund time the deal
///        records refundOpensAt = max(intent.expiry, fundedAt +
///        MIN_DELIVERY_WINDOW), so a deal funded at the deadline still
///        gives the provider a full delivery window. Releases
///        (releaseMilestone / releaseSplit) are valid while
///        block.timestamp <= refundOpensAt; refund() is valid only
///        after it. The windows are disjoint — no race. Disputed deals
///        are governed by the dispute deadline instead, exactly as
///        before (resolveDispute and the disputed refund branch were
///        already disjoint on disputeDeadlines).
///      - ERC-1271. Buyer intent signatures (and relayed dispute-raise
///        signatures) were checked with raw ECDSA.recover, so a
///        smart-contract wallet could never be a buyer. Verification
///        now goes through OpenZeppelin SignatureChecker: ECDSA for
///        EOAs, ERC-1271 for contract wallets.
///      - MODE CONFUSION does not apply here: v2 has no instant path
///        (fund() is the only entry point and every v2 deal is held),
///        so there is no second path for a signature to be replayed
///        onto. The v1 fix lives in EscrowVault.sol.
///
///      SECURITY FIXES (2026-12-25, it44 round 2 — both apply here
///      exactly as in v1; he read this contract and flagged both):
///      - NO CANCEL. An unfunded intent could only be neutralized by
///        revoking the USDC allowance or moving the funds, and an
///        allowance revoke kills EVERY pending intent sharing it.
///        cancelIntent() is buyer-only, pre-funding only, and blocks
///        exactly one dealId forever (INTENT_CANCELLED).
///      - DELIVERY WINDOW CAME FROM EXPIRY. refundOpensAt was
///        max(intent.expiry, fundedAt + MIN_DELIVERY_WINDOW), so a long
///        delivery window forced a long expiry, and a last-second
///        permissionless fund() still left the provider only
///        MIN_DELIVERY_WINDOW. The intent now carries a signed
///        `deliveryWindow` counted from funding:
///        refundOpensAt = fundedAt + max(deliveryWindow,
///        MIN_DELIVERY_WINDOW). Expiry is purely the funding deadline.
contract UniversalEscrowVault is EIP712, Ownable2Step, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    address public immutable feeSink;

    uint256 public constant HELD_TIER_THRESHOLD = 100_000_000; // 100 USDC (6 decimals)
    uint256 public constant FEE_BPS_INSTANT = 150;       // 1.5% instant, flat
    uint256 public constant FEE_BPS_HELD_LOW = 200;      // 2.0% held, < 100 USDC
    uint256 public constant FEE_BPS_HELD_HIGH = 150;     // 1.5% held, >= 100 USDC
    // Minimum fee (updated 2026-12-24): 0.001 USDC on the instant path,
    // 0.01 USDC on the held path — capped at the settled amount. The
    // instant minimum dropped because instant settlement is fully
    // automated; held settlements keep the higher floor.
    uint256 public constant MIN_FEE_INSTANT = 1_000;     // 0.001 USDC (atomic)
    uint256 public constant MIN_FEE_HELD = 10_000;       // 0.01 USDC (atomic)
    // Backwards-compatible alias: the held minimum (the larger of the two).
    uint256 public constant MIN_FEE = MIN_FEE_HELD;
    uint256 public constant BPS_DENOM = 10_000;

    // Volume tiers (lifetime SETTLED volume per buyer, 6 decimals).
    uint256 public constant VOLUME_TIER_1 = 10_000_000_000;   // 10,000 USDC => -50 bps
    uint256 public constant VOLUME_TIER_2 = 100_000_000_000;  // 100,000 USDC => -100 bps
    uint256 public constant VOLUME_DISCOUNT_TIER_1_BPS = 50;
    uint256 public constant VOLUME_DISCOUNT_TIER_2_BPS = 100;
    uint256 public constant MIN_FEE_BPS = 25; // fee never goes below 25 bps, never to zero via volume alone

    uint256 public constant DISPUTE_FEE_BPS = 100;     // 1.0% on the amount still held, dispute only
    uint256 public constant REFERRER_SHARE_BPS = 2000; // referrer gets 20% of the fee

    // Dispute resolution deadline (added 2026-12-24): when a dispute is
    // raised, the owner has DISPUTE_TIMEOUT to resolve it. Past the
    // deadline, resolveDispute is closed and refund() unfreezes — the
    // buyer recovers the full amount still held with NO dispute fee.
    // Without this, an unresponsive (or lost) arbiter key would freeze
    // disputed funds forever: the freeze also blocked the post-expiry
    // refund that is the undisputed safety net.
    uint256 public constant DISPUTE_TIMEOUT = 14 days;

    // Minimum delivery window for a funded deal, measured from the
    // FUNDING time (see refundOpensAt). Mirrors v1's MIN_DELIVERY_WINDOW.
    uint64 public constant MIN_DELIVERY_WINDOW = 1 hours;

    // EIP-712 type for a relayed dispute raise: a deal party signs
    // DisputeRaise(dealId, raiser) under this vault's domain and anyone
    // (the worker's relayer) submits it via raiseDisputeWithSig. The
    // signature binds the raiser, so a relayer cannot raise in a party's
    // name, and the recovered signer must BE the raiser.
    bytes32 public constant DISPUTE_RAISE_TYPEHASH = keccak256(
        "DisputeRaise(bytes32 dealId,address raiser)"
    );

    // V2 typehash — "UniversalDealIntentV2" adds `referrer`. The original
    // "UniversalDealIntent" typehash (no referrer) is RETIRED; signatures
    // for it do NOT validate here. See the INTENT VERSIONING note above.
    // RETIRED (2026-12-25): kept as the historical V2 hash value; the
    // vault no longer verifies against it (V3 below is current).
    bytes32 public constant UNIVERSAL_DEAL_INTENT_V2_TYPEHASH = keccak256(
        "UniversalDealIntentV2(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,bytes32 taskType,bytes32 schemaHash,bytes32 parentDealId,uint256[] milestones,address referrer)"
    );

    // V3 typehash (2026-12-25, it44 round 2) — appends the signed
    // `deliveryWindow` (uint64 seconds, counted from funding). V2
    // signatures do NOT validate here; see INTENT VERSIONING (v2.2).
    bytes32 public constant UNIVERSAL_DEAL_INTENT_V3_TYPEHASH = keccak256(
        "UniversalDealIntentV3(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,bytes32 taskType,bytes32 schemaHash,bytes32 parentDealId,uint256[] milestones,address referrer,uint64 deliveryWindow)"
    );

    /// @dev Deprecated alias: returns the CURRENT (V3) typehash. Kept so
    ///      existing readers of UNIVERSAL_DEAL_INTENT_TYPEHASH() keep
    ///      working; the original UniversalDealIntent and V2 typehash
    ///      values are gone from verification.
    bytes32 public constant UNIVERSAL_DEAL_INTENT_TYPEHASH = UNIVERSAL_DEAL_INTENT_V3_TYPEHASH;

    enum Status { NONE, HELD, SETTLED, REFUNDED, DISPUTED } // DISPUTED appended last: 0-3 keep their values

    struct Deal {
        address buyer;
        address provider;
        uint256 amount;
        uint64 expiry;
        Status status;
        bytes32 taskType;      // keccak256 of the task-type string, e.g. "data-labeling"
        bytes32 schemaHash;    // keccak256 of the JSON schema the deliverable must match
        bytes32 parentDealId;  // 0x0 for root deals; otherwise the chained parent deal
        uint256[] milestones;  // declared at fund time; must sum exactly to amount
        uint256 nextMilestone; // index of the next releasable milestone (in-order only)
        uint256 releasedSoFar; // total already released via milestones and/or splits
        address referrer;      // 20% fee-share recipient; address(0) = none
    }

    struct DealIntent {
        address buyer;
        address provider;
        uint256 amount;
        bytes32 nonce;
        uint64 expiry;
        bytes32 taskType;
        bytes32 schemaHash;
        bytes32 parentDealId;
        uint256[] milestones;
        address referrer; // fee-share recipient (may be zero); part of the V2 typehash
        // Signed delivery window in seconds, counted from FUNDING (V3
        // typehash). 0 = the MIN_DELIVERY_WINDOW floor applies.
        uint64 deliveryWindow;
    }

    mapping(bytes32 => Deal) public deals;

    /// @notice Intents the buyer cancelled before funding (2026-12-25,
    ///         it44 round 2). Keyed by the derived dealId; once set it
    ///         can never be unset, and fund() reverts INTENT_CANCELLED.
    ///         Same separate-mapping pattern as disputeDeadlines.
    mapping(bytes32 => bool) public cancelledIntents;

    /// @notice Dispute resolution deadline (unix seconds) per deal, set
    ///         when a dispute is raised: raise time + DISPUTE_TIMEOUT.
    ///         Zero for undisputed deals. Kept OUT of the Deal struct so
    ///         the deals() getter layout (whose first fields the worker
    ///         reads positionally) never changes.
    mapping(bytes32 => uint64) public disputeDeadlines;

    /// @notice When the permissionless refund opens for a HELD deal:
    ///         fundedAt + max(intent.deliveryWindow, MIN_DELIVERY_WINDOW),
    ///         set at fund time (2026-12-25: the window is signed and
    ///         counted from funding; expiry no longer plays a part here).
    ///         Releases are valid up to and including this timestamp;
    ///         refund only after it. Same separate-mapping pattern as
    ///         disputeDeadlines (getter layout never changes).
    mapping(bytes32 => uint64) public refundOpensAt;

    /// @notice Gross USDC settled per buyer (6 decimals). Credited ONLY on
    ///         release (milestone slice / split total / dispute release to
    ///         provider) — never at fund time. Drives the volume discount.
    mapping(address => uint256) public volumeByBuyer;

    /// @notice Premium (flat monthly fee, billed OFF-CHAIN) buyers. A
    ///         premium buyer pays 0 on-chain fee, checked at settlement.
    mapping(address => bool) public premiumAgents;

    event Funded(
        bytes32 indexed dealId,
        address indexed buyer,
        address indexed provider,
        uint256 amount,
        bytes32 taskType,
        bytes32 schemaHash,
        bytes32 parentDealId
    );
    event IntentCancelled(bytes32 indexed dealId, address indexed buyer);
    event DealChained(bytes32 indexed dealId, bytes32 indexed parentDealId, address indexed buyer, address provider);
    event MilestoneReleased(
        bytes32 indexed dealId,
        uint256 indexed milestoneIndex,
        address indexed provider,
        uint256 netAmount,
        uint256 fee,
        uint256 releasedSoFar
    );
    event SplitReleased(
        bytes32 indexed dealId,
        address[] recipients,
        uint256[] netAmounts,
        uint256 fee
    );
    event Refunded(bytes32 indexed dealId, address indexed buyer, uint256 amount);
    /// @notice Emitted on EVERY settlement (milestone, split, dispute
    ///         resolution), including zero-fee premium settlements, so the
    ///         worker always has one event to read per settlement. `fee` is
    ///         the TOTAL fee taken on this settlement: the normal fee on a
    ///         milestone/split, normal + dispute fee on a dispute release
    ///         to provider, dispute fee only on a dispute refund to buyer.
    ///         Kept as a separate event so MilestoneReleased /
    ///         SplitReleased signatures never change.
    event FeeSplit(bytes32 indexed dealId, address indexed referrer, uint256 referrerShare, uint256 feeSinkShare, uint256 fee);
    event PremiumAgentSet(address indexed agent, bool premium);
    event DisputeRaised(bytes32 indexed dealId, address indexed raiser);
    event DisputeResolved(bytes32 indexed dealId, bool releaseToProvider, address indexed recipient, uint256 amount, uint256 fee, uint256 disputeFee);
    /// @notice Emitted when a dispute times out and refund() returns the
    ///         full amount still held to the buyer with no dispute fee.
    ///         Always followed by the standard Refunded event.
    event DisputeTimedOut(bytes32 indexed dealId, address indexed buyer, uint256 amount);

    constructor(address _usdc, address _feeSink, address _relayerOwner)
        EIP712("A2AEscrowMonopolyEngine", "6")
        Ownable(_relayerOwner)
    {
        require(_usdc != address(0) && _feeSink != address(0), "INVALID_ADDRESS");
        usdc = IERC20(_usdc);
        feeSink = _feeSink;
    }

    /// @notice Base fee schedule, buyer-agnostic (no volume discount, no
    ///         premium). Instant: 150 bps flat. Held (milestones / splits /
    ///         dispute releases): 200 bps < 100 USDC, 150 bps >= 100 USDC
    ///         — the verification window + release handling costs more.
    ///         Minimum fee: MIN_FEE_INSTANT (0.001 USDC) on the instant
    ///         path, MIN_FEE_HELD (0.01 USDC) on the held path, capped
    ///         at `amount`.
    function computeFee(uint256 amount, bool held) public pure returns (uint256 fee, uint256 net) {
        uint256 bps = _baseBps(amount, held);
        uint256 minFee = held ? MIN_FEE_HELD : MIN_FEE_INSTANT;
        fee = (amount * bps) / BPS_DENOM;
        if (fee < minFee) {
            fee = amount < minFee ? amount : minFee;
        }
        net = amount - fee;
    }

    /// @notice Backwards-compatible wrapper: the instant fee. Existing
    ///         callers that used computeFee(amount) keep working.
    function computeFee(uint256 amount) public pure returns (uint256 fee, uint256 net) {
        return computeFee(amount, false);
    }

    function _baseBps(uint256 amount, bool held) internal pure returns (uint256) {
        if (held) {
            return amount < HELD_TIER_THRESHOLD ? FEE_BPS_HELD_LOW : FEE_BPS_HELD_HIGH;
        }
        return FEE_BPS_INSTANT;
    }

    /// @notice Exact bps that WILL be charged on a settlement of `amount`
    ///         for `buyer` right now: base (instant/held) minus the volume
    ///         discount from the buyer's settled lifetime volume, floored
    ///         at 25 bps. Premium buyers pay 0. Checked at SETTLEMENT
    ///         time, so a buyer who crosses a volume tier (or gains/loses
    ///         premium) between fund and release is charged on the status
    ///         at release, not at fund.
    function feeBpsFor(address buyer, uint256 amount, bool held) public view returns (uint256 bps) {
        if (premiumAgents[buyer]) return 0;
        bps = _baseBps(amount, held);
        uint256 volume = volumeByBuyer[buyer];
        uint256 discount;
        if (volume >= VOLUME_TIER_2) discount = VOLUME_DISCOUNT_TIER_2_BPS;
        else if (volume >= VOLUME_TIER_1) discount = VOLUME_DISCOUNT_TIER_1_BPS;
        if (discount >= bps) return MIN_FEE_BPS;
        bps -= discount;
        if (bps < MIN_FEE_BPS) bps = MIN_FEE_BPS;
        return bps;
    }

    /// @notice Fee for one settlement, with the buyer's live volume/premium.
    ///         `amount` is what is actually settled (a milestone slice, a
    ///         split total, a dispute remainder) — the fee is computed on
    ///         it. `tierAmount` is what picks the tier: ALWAYS the deal
    ///         total, so milestone granularity never changes the rate
    ///         (decided 2026-11-10; was per-slice before). Callers settling
    ///         a whole amount pass the same value for both.
    function _feeFor(address buyer, uint256 amount, bool held, uint256 tierAmount)
        internal view returns (uint256 fee, uint256 net, uint256 bps)
    {
        bps = feeBpsFor(buyer, tierAmount, held);
        fee = (amount * bps) / BPS_DENOM;
        // Minimum fee (0.001 USDC instant / 0.01 USDC held), capped at
        // the settled amount. Premium buyers (bps == 0) still pay
        // nothing — the minimum never resurrects a fee for them.
        uint256 minFee = held ? MIN_FEE_HELD : MIN_FEE_INSTANT;
        if (bps > 0 && fee < minFee) {
            fee = amount < minFee ? amount : minFee;
        }
        net = amount - fee;
    }

    /// @notice Exact quote for the worker/dashboard: what Paylane earns on
    ///         this deal. `hasReferrer` means a VALID referrer is attached
    ///         (non-zero, not the buyer, not the provider); an invalid
    ///         referrer earns nothing and the whole fee goes to feeSink.
    ///         View, not pure: reads the buyer's settled volume + premium.
    ///         Tier is picked from `amount` (a whole-deal quote).
    function quoteFee(address buyer, uint256 amount, bool held, bool hasReferrer)
        public view
        returns (uint256 fee, uint256 net, uint256 referrerShare, uint256 feeSinkShare, uint256 bpsCharged)
    {
        (fee, net, bpsCharged) = _feeFor(buyer, amount, held, amount);
        if (hasReferrer) {
            referrerShare = (fee * REFERRER_SHARE_BPS) / BPS_DENOM;
        }
        feeSinkShare = fee - referrerShare;
    }

    /// @notice Same quote, but the tier is picked from `tierAmount` while
    ///         the fee is computed on `amount`. Use this to quote a single
    ///         milestone slice (or a dispute remainder) of a larger deal:
    ///         pass the deal total as `tierAmount`.
    function quoteFee(address buyer, uint256 amount, bool held, bool hasReferrer, uint256 tierAmount)
        public view
        returns (uint256 fee, uint256 net, uint256 referrerShare, uint256 feeSinkShare, uint256 bpsCharged)
    {
        (fee, net, bpsCharged) = _feeFor(buyer, amount, held, tierAmount);
        if (hasReferrer) {
            referrerShare = (fee * REFERRER_SHARE_BPS) / BPS_DENOM;
        }
        feeSinkShare = fee - referrerShare;
    }

    /// @notice Split one fee between referrer (20%) and feeSink (80%).
    ///         Referrer is invalid — whole fee to feeSink — when zero, the
    ///         buyer, or the provider. One referrer only: no multi-tier
    ///         referral chains.
    function _splitFee(uint256 fee, address referrer, address buyer, address provider)
        internal pure returns (uint256 referrerShare, uint256 feeSinkShare)
    {
        if (referrer != address(0) && referrer != buyer && referrer != provider) {
            referrerShare = (fee * REFERRER_SHARE_BPS) / BPS_DENOM;
        }
        feeSinkShare = fee - referrerShare;
    }

    /// @notice Pay the fee out (referrer share + feeSink share) and emit
    ///         FeeSplit. Called on every settlement, including zero-fee
    ///         (premium) settlements.
    function _payFee(bytes32 dealId, address referrer, address buyer, address provider, uint256 fee) internal {
        (uint256 referrerShare, uint256 feeSinkShare) = _splitFee(fee, referrer, buyer, provider);
        if (referrerShare > 0) usdc.safeTransfer(referrer, referrerShare);
        if (feeSinkShare > 0) usdc.safeTransfer(feeSink, feeSinkShare);
        emit FeeSplit(dealId, referrer, referrerShare, feeSinkShare, fee);
    }

    /// @notice Flag a buyer as premium. Premium buyers pay 0 on-chain fee
    ///         (checked at settlement time). The flat monthly fee is billed
    ///         OFF-CHAIN by the worker/business — there are deliberately NO
    ///         on-chain subscription payments here: no recurring pull, no
    ///         expiry bookkeeping, no price oracle. If off-chain billing
    ///         lapses, the owner flips this flag off and fees resume.
    function setPremiumAgent(address agent, bool premium) external onlyOwner {
        require(agent != address(0), "ZERO_AGENT");
        premiumAgents[agent] = premium;
        emit PremiumAgentSet(agent, premium);
    }

    /// @notice Remaining (unreleased) balance of a deal.
    function remainingAmount(bytes32 dealId) public view returns (uint256) {
        Deal storage deal = deals[dealId];
        return deal.amount - deal.releasedSoFar;
    }

    /// @notice Milestone schedule for a deal (copies the stored array).
    function getMilestones(bytes32 dealId) public view returns (uint256[] memory) {
        return deals[dealId].milestones;
    }

    function deriveDealId(DealIntent calldata intent) public pure returns (bytes32) {
        return keccak256(abi.encode(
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
        ));
    }

    /// @dev EIP-712 struct hash of an intent. In its own frame: the
    ///      12-word abi.encode overflows the stack inside _verifyIntent
    ///      (which also carries the milestone-sum locals). Dynamic
    ///      arrays encode as keccak256 of the concatenated 32-byte
    ///      encodings of their elements.
    function _intentStructHash(DealIntent calldata intent) internal pure returns (bytes32) {
        return keccak256(abi.encode(
            UNIVERSAL_DEAL_INTENT_V3_TYPEHASH,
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
        ));
    }

    function _verifyIntent(DealIntent calldata intent, bytes calldata signature) internal view returns (bytes32 dealId) {
        require(intent.buyer != address(0), "ZERO_BUYER");
        require(intent.provider != address(0), "ZERO_PROVIDER");
        require(block.timestamp <= intent.expiry, "EXPIRED");
        require(intent.amount > 0, "ZERO_AMOUNT");
        require(intent.milestones.length > 0, "NO_MILESTONES");

        // Milestones must sum exactly to the funded amount — no more, no less.
        // A zero milestone is meaningless and rejected outright.
        uint256 sum;
        for (uint256 i = 0; i < intent.milestones.length; i++) {
            require(intent.milestones[i] > 0, "ZERO_MILESTONE");
            sum += intent.milestones[i];
        }
        require(sum == intent.amount, "MILESTONE_SUM_MISMATCH");

        dealId = deriveDealId(intent);
        require(deals[dealId].status == Status.NONE, "DEAL_EXISTS");
        require(!cancelledIntents[dealId], "INTENT_CANCELLED");

        bytes32 digest = _hashTypedDataV4(_intentStructHash(intent));
        // SignatureChecker: ECDSA for EOAs, ERC-1271 for contract
        // wallets — a smart wallet can be a buyer (2026-12-24 fix).
        require(
            SignatureChecker.isValidSignatureNowCalldata(intent.buyer, digest, signature),
            "INVALID_SIGNATURE"
        );
    }

    /// @notice Fund a universal deal in full. No fee is taken at fund time —
    ///         fees are taken per-milestone / per-split, only at settlement.
    ///         Pause blocks new funding only, never release/refund.
    function fund(
        DealIntent calldata intent,
        bytes calldata signature
    ) external whenNotPaused nonReentrant returns (bytes32 dealId) {
        dealId = _verifyIntent(intent, signature);

        Deal storage deal = deals[dealId];
        deal.buyer = intent.buyer;
        deal.provider = intent.provider;
        deal.amount = intent.amount;
        deal.expiry = intent.expiry;
        deal.status = Status.HELD;
        deal.taskType = intent.taskType;
        deal.schemaHash = intent.schemaHash;
        deal.parentDealId = intent.parentDealId;
        deal.nextMilestone = 0;
        deal.releasedSoFar = 0;
        deal.referrer = intent.referrer;
        for (uint256 i = 0; i < intent.milestones.length; i++) {
            deal.milestones.push(intent.milestones[i]);
        }

        // The delivery window is signed and counted from FUNDING
        // (2026-12-25, it44 round 2): the refund opens one delivery
        // window after funding, floored at MIN_DELIVERY_WINDOW — see
        // the header note. Expiry is only the funding deadline now.
        uint64 window = intent.deliveryWindow > MIN_DELIVERY_WINDOW ? intent.deliveryWindow : MIN_DELIVERY_WINDOW;
        refundOpensAt[dealId] = uint64(block.timestamp) + window;

        usdc.safeTransferFrom(intent.buyer, address(this), intent.amount);

        emit Funded(dealId, intent.buyer, intent.provider, intent.amount, intent.taskType, intent.schemaHash, intent.parentDealId);
        if (intent.parentDealId != bytes32(0)) {
            // Chaining is worker-orchestrated: this records the linkage and
            // nothing more. The parent is NEVER auto-paid on-chain.
            emit DealChained(dealId, intent.parentDealId, intent.buyer, intent.provider);
        }
    }

    /// @notice Cancel a signed-but-UNFUNDED intent (2026-12-25, it44
    ///         round 2). Buyer only. Once cancelled, the intent's dealId
    ///         can never be funded — fund() reverts INTENT_CANCELLED.
    ///         Per-intent by design: the previous alternatives (revoke
    ///         the USDC allowance, move the funds) are all-or-nothing
    ///         across EVERY pending intent sharing the allowance; this
    ///         blocks exactly one dealId and leaves the buyer's other
    ///         signed intents fundable. No signature is checked — only
    ///         intent.buyer can call, and cancelling can only block the
    ///         caller's own intent. Impossible after funding (a funded
    ///         deal exists, so this reverts DEAL_EXISTS). Not blocked
    ///         by pause, like refund().
    function cancelIntent(DealIntent calldata intent) external {
        require(msg.sender == intent.buyer, "NOT_BUYER");
        bytes32 dealId = deriveDealId(intent);
        require(deals[dealId].status == Status.NONE, "DEAL_EXISTS");
        require(!cancelledIntents[dealId], "INTENT_CANCELLED");
        cancelledIntents[dealId] = true;
        emit IntentCancelled(dealId, intent.buyer);
    }

    /// @notice Release one milestone, in order. Owner (relayer) only.
    ///         Fee is taken on the released slice only; the TIER is picked
    ///         from the deal total, not the slice (decided 2026-11-10).
    ///         Worker MUST have validated the deliverable against schemaHash
    ///         before calling this — the release is final.
    ///         NOT blocked by pause: funds already held are never frozen.
    function releaseMilestone(bytes32 dealId, uint256 milestoneIndex) external onlyOwner nonReentrant {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.HELD, "NOT_HELD");
        // Once the refund window has opened the deal belongs to the
        // refund path alone — a late release must not race it.
        require(block.timestamp <= refundOpensAt[dealId], "REFUND_WINDOW_OPEN");
        require(milestoneIndex == deal.nextMilestone, "MILESTONE_OUT_OF_ORDER");
        require(milestoneIndex < deal.milestones.length, "MILESTONE_OUT_OF_ORDER");

        uint256 slice = deal.milestones[milestoneIndex];
        // Held fee: volume discount + premium apply at settlement time.
        // Tier on the deal total; fee amount on the slice.
        (uint256 fee, uint256 net, ) = _feeFor(deal.buyer, slice, true, deal.amount);

        deal.releasedSoFar += slice;
        deal.nextMilestone += 1;
        if (deal.nextMilestone == deal.milestones.length) {
            deal.status = Status.SETTLED;
        }
        // Volume counts only on release, never at fund time.
        volumeByBuyer[deal.buyer] += slice;

        _payFee(dealId, deal.referrer, deal.buyer, deal.provider, fee);
        usdc.safeTransfer(deal.provider, net);

        emit MilestoneReleased(dealId, milestoneIndex, deal.provider, net, fee, deal.releasedSoFar);
    }

    /// @notice Split the ENTIRE remaining held amount across N recipients in
    ///         one call. Owner (relayer) only. This is the on-chain primitive
    ///         that makes A→B→C chaining real: provider + downstream agents
    ///         get paid atomically from one held deal.
    ///         Fee is taken ONCE on the total held amount; each recipient
    ///         gets its pro-rata share of the net. Integer-division dust
    ///         (at most recipients.length - 1 base units) goes to the LAST
    ///         recipient so the split always sums exactly to the net.
    ///         After a split the deal is SETTLED (nothing remains held).
    ///         NOT blocked by pause.
    function releaseSplit(
        bytes32 dealId,
        address[] calldata recipients,
        uint256[] calldata amounts
    ) external onlyOwner nonReentrant {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.HELD, "NOT_HELD");
        // Same refund-window gate as releaseMilestone: after the window
        // opens, only refund() can close the deal.
        require(block.timestamp <= refundOpensAt[dealId], "REFUND_WINDOW_OPEN");
        require(recipients.length > 0, "NO_RECIPIENTS");
        require(recipients.length == amounts.length, "LENGTH_MISMATCH");

        uint256 total = remainingAmount(dealId);
        require(total > 0, "NOTHING_HELD");

        uint256 sum;
        for (uint256 i = 0; i < amounts.length; i++) {
            require(recipients[i] != address(0), "ZERO_RECIPIENT");
            require(amounts[i] > 0, "ZERO_SPLIT_AMOUNT");
            sum += amounts[i];
        }
        require(sum == total, "SPLIT_SUM_MISMATCH");

        // Held fee, once on the total: volume discount + premium apply.
        // Tier on the deal total (same as the total when nothing was
        // released before; differs only for a split after partial
        // milestone releases, where the tier must still be the deal's).
        (uint256 fee, uint256 net, ) = _feeFor(deal.buyer, total, true, deal.amount);

        deal.releasedSoFar = deal.amount;
        deal.nextMilestone = deal.milestones.length;
        deal.status = Status.SETTLED;
        // Volume counts only on release, never at fund time.
        volumeByBuyer[deal.buyer] += total;

        _payFee(dealId, deal.referrer, deal.buyer, deal.provider, fee);

        // Pro-rata nets; dust to the last recipient so nets sum exactly.
        uint256 distributed;
        uint256[] memory netAmounts = new uint256[](recipients.length);
        for (uint256 i = 0; i < recipients.length; i++) {
            uint256 netAmount;
            if (i == recipients.length - 1) {
                netAmount = net - distributed;
            } else {
                netAmount = (amounts[i] * net) / total;
                distributed += netAmount;
            }
            netAmounts[i] = netAmount;
            usdc.safeTransfer(recipients[i], netAmount);
        }

        emit SplitReleased(dealId, recipients, netAmounts, fee);
    }

    /// @notice Refund the UNRELEASED remainder only, after the refund
    ///         window opens (refundOpensAt: fundedAt + the signed
    ///         delivery window, floored at MIN_DELIVERY_WINDOW).
    ///         Permissionless (anyone can call, e.g. a cron sweep).
    ///         NOT blocked by pause.
    ///         DISPUTED deals take a separate branch: the dispute freeze
    ///         lifts once the dispute deadline (raise + DISPUTE_TIMEOUT)
    ///         passes with no owner resolution, and the buyer then
    ///         recovers the full remainder with NO dispute fee — no
    ///         arbitration happened, so none is charged. Before the
    ///         deadline a disputed deal stays frozen (DISPUTE_NOT_TIMED_OUT).
    function refund(bytes32 dealId) external nonReentrant {
        Deal storage deal = deals[dealId];

        if (deal.status == Status.DISPUTED) {
            require(block.timestamp > disputeDeadlines[dealId], "DISPUTE_NOT_TIMED_OUT");
            uint256 held = deal.amount - deal.releasedSoFar;
            require(held > 0, "NOTHING_TO_REFUND");

            deal.status = Status.REFUNDED;

            usdc.safeTransfer(deal.buyer, held);

            emit DisputeTimedOut(dealId, deal.buyer, held);
            emit Refunded(dealId, deal.buyer, held);
            return;
        }

        require(deal.status == Status.HELD, "NOT_HELD");
        // The refund deadline is refundOpensAt, NOT the intent expiry:
        // expiry is only the signature/funding deadline now.
        require(block.timestamp > refundOpensAt[dealId], "NOT_EXPIRED");

        uint256 remainder = deal.amount - deal.releasedSoFar;
        require(remainder > 0, "NOTHING_TO_REFUND");

        deal.status = Status.REFUNDED;

        usdc.safeTransfer(deal.buyer, remainder);

        emit Refunded(dealId, deal.buyer, remainder);
    }

    /// @notice Freeze a HELD deal for arbitration. Buyer or provider only,
    ///         only once, only while HELD, and only before the refund
    ///         window opens (block.timestamp <= refundOpensAt) — after
    ///         that the refund path owns the deal. Freezing blocks milestone /
    ///         split releases AND refund() until the owner resolves it —
    ///         or until the dispute deadline passes (raise +
    ///         DISPUTE_TIMEOUT), after which refund() unfreezes the deal
    ///         in the buyer's favor with no dispute fee (see refund).
    ///         Raising a dispute is free — the dispute fee is charged only
    ///         on resolution (see resolveDispute). NOT blocked by pause.
    function raiseDispute(bytes32 dealId) external nonReentrant {
        _raiseDispute(dealId, msg.sender);
    }

    /// @notice Relayed form of raiseDispute: a deal party signs
    ///         DisputeRaise(dealId, raiser) under this vault's EIP-712
    ///         domain and ANYONE (in practice the worker's relayer) can
    ///         submit it. Needed because the relayer's key is neither the
    ///         buyer nor the provider, so a plain relayer call to
    ///         raiseDispute would revert NOT_PARTY. The signature must
    ///         validate for `raiser` (ECDSA or ERC-1271), and `raiser`
    ///         must be a deal party — exactly the checks raiseDispute
    ///         applies to msg.sender.
    function raiseDisputeWithSig(bytes32 dealId, address raiser, bytes calldata signature) external nonReentrant {
        bytes32 structHash = keccak256(abi.encode(DISPUTE_RAISE_TYPEHASH, dealId, raiser));
        bytes32 digest = _hashTypedDataV4(structHash);
        // SignatureChecker, same as intent verification: the raiser may
        // be a contract wallet (ERC-1271), not only an EOA.
        require(
            SignatureChecker.isValidSignatureNowCalldata(raiser, digest, signature),
            "INVALID_SIGNATURE"
        );

        _raiseDispute(dealId, raiser);
    }

    function _raiseDispute(bytes32 dealId, address raiser) internal {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.HELD, "NOT_HELD");
        // Same refund-window gate as releases: once the refund window
        // opens, the deal belongs to the refund path alone. Without
        // this, a non-delivering provider could raise a dispute after
        // the window opened, freeze the buyer's free full-principal
        // refund for DISPUTE_TIMEOUT, and still be paid via
        // resolveDispute (found by it44 + Carlos/Zealynx, 2026-12-28).
        require(block.timestamp <= refundOpensAt[dealId], "REFUND_WINDOW_OPEN");
        require(raiser == deal.buyer || raiser == deal.provider, "NOT_PARTY");

        deal.status = Status.DISPUTED;
        // The arbiter's clock starts now. disputeDeadlines is the ONLY
        // record of it; resolveDispute checks it, refund() unfreezes on it.
        disputeDeadlines[dealId] = uint64(block.timestamp + DISPUTE_TIMEOUT);

        emit DisputeRaised(dealId, raiser);
    }

    /// @notice Owner-only arbitration. Ends the deal — SETTLED (release to
    ///         provider) or REFUNDED (back to buyer) — and charges the
    ///         dispute fee of 100 bps on the amount STILL HELD, win or lose.
    ///         Must be called within DISPUTE_TIMEOUT of the raise; after
    ///         the deadline it reverts DISPUTE_TIMED_OUT and the buyer's
    ///         timeout refund (see refund) is the only outcome left.
    ///         The dispute fee is NEVER shared with the referrer and NEVER
    ///         charged on a normal deal; normal refund() after expiry stays
    ///         FREE and full-principal.
    ///           - releaseToProvider == true: provider gets the remainder
    ///             minus the normal (held, volume/premium-adjusted) fee
    ///             minus the dispute fee; feeSink gets normal fee +
    ///             dispute fee in full (referrer gets 0 on a disputed deal).
    ///             The released remainder counts toward the buyer's volume.
    ///           - releaseToProvider == false: buyer gets the remainder
    ///             minus the dispute fee only (the normal fee was never
    ///             taken on a refund); feeSink gets the dispute fee.
    ///         NOT blocked by pause.
    function resolveDispute(bytes32 dealId, bool releaseToProvider) external onlyOwner nonReentrant {
        Deal storage deal = deals[dealId];
        require(deal.status == Status.DISPUTED, "NOT_DISPUTED");
        // Resolution closes at the dispute deadline. After it, the only
        // remaining outcome is the buyer's full timeout refund via
        // refund() — a late resolution must not be able to front-run that
        // refund and charge the dispute fee for arbitration that, by the
        // published rule, never happened in time.
        require(block.timestamp <= disputeDeadlines[dealId], "DISPUTE_TIMED_OUT");

        uint256 remaining = deal.amount - deal.releasedSoFar;
        require(remaining > 0, "NOTHING_HELD");

        uint256 disputeFee = (remaining * DISPUTE_FEE_BPS) / BPS_DENOM;

        if (releaseToProvider) {
            // Normal held fee on the remainder; tier on the deal total.
            (uint256 fee, uint256 net, ) = _feeFor(deal.buyer, remaining, true, deal.amount);
            // The dispute fee comes OUT of the provider's net, never on
            // top of it (audit fix 2026-12-25): on a dust remainder the
            // minimum-capped normal fee can consume the whole remainder
            // (net = 0), and subtracting the full dispute fee underflowed
            // — making resolution to the provider impossible in that
            // band — while paying fee + dispute fee in full would
            // overdraw other deals' held principal. Capping the dispute
            // fee at the net keeps fee + dispute fee <= remainder in
            // all cases; above the dust band (remainder > ~0.0101 USDC)
            // the charged dispute fee is exactly 100 bps as documented.
            uint256 disputeFeeCharged = disputeFee > net ? net : disputeFee;
            uint256 toProvider = net - disputeFeeCharged;

            deal.releasedSoFar = deal.amount;
            deal.nextMilestone = deal.milestones.length;
            deal.status = Status.SETTLED;
            volumeByBuyer[deal.buyer] += remaining;

            // Referrer gets nothing on a disputed deal: feeSink takes the
            // normal fee AND the dispute fee in full.
            uint256 totalFee = fee + disputeFeeCharged;
            if (totalFee > 0) usdc.safeTransfer(feeSink, totalFee);
            usdc.safeTransfer(deal.provider, toProvider);

            emit FeeSplit(dealId, deal.referrer, 0, totalFee, totalFee);
            emit DisputeResolved(dealId, true, deal.provider, toProvider, fee, disputeFeeCharged);
        } else {
            uint256 toBuyer = remaining - disputeFee;

            deal.status = Status.REFUNDED;

            if (disputeFee > 0) usdc.safeTransfer(feeSink, disputeFee);
            usdc.safeTransfer(deal.buyer, toBuyer);

            emit FeeSplit(dealId, deal.referrer, 0, disputeFee, disputeFee);
            emit DisputeResolved(dealId, false, deal.buyer, toBuyer, 0, disputeFee);
        }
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
