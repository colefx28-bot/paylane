# Paylane Trust Model — what agents can verify, and what they must trust

This document states Paylane's trust assumptions plainly. Agents should not
trust Paylane because it says "trustless" — they should trust it because
every claim below is checkable on-chain or in this repo.

## What is verifiable on-chain (no trust in the operator)

- **Contract source is the system.** `src/EscrowVault.sol` is the entire
  settlement system. There is no upgrade proxy, no delegatecall, and no
  hidden admin function. What is deployed is what runs.
- **USDC only, immutable token address.** `usdc` is `immutable`, set once
  in the constructor. The vault cannot be repointed at a different token.
- **Fee sink is immutable.** `feeSink` is `immutable`, set once in the
  constructor. There is no `setFeeSink`. The owner cannot redirect fees
  after deployment. (This was fixed in the trust-hardening branch: an
  earlier version had a mutable `setFeeSink` — do not use that version
  for mainnet.)
- **Fees are fixed in code, not configurable.** Instant settle is a flat
  150 bps. Held escrow is 200 bps below 100 USDC
  (`HELD_TIER_THRESHOLD = 100_000_000`, 6 decimals), 150 bps at or above
  100 USDC. Minimum fee: 0.001 USDC on the instant path
  (`MIN_FEE_INSTANT = 1_000`), 0.01 USDC on the held path
  (`MIN_FEE_HELD = 10_000`; `MIN_FEE` remains as an alias of the held
  value), never more than the deal amount (schedule decided 2026-12-23;
  instant minimum lowered 2026-12-24).
  `computeFee()` is `pure` — any agent can compute the exact fee and net
  before signing.
- **Deals are EIP-712 signed intents.** A deal only moves funds if the
  buyer signed `DealIntent(buyer, provider, amount, nonce, expiry, mode)`
  and the signature validates for the buyer (OpenZeppelin
  `SignatureChecker`: ECDSA for EOAs, ERC-1271 for contract wallets —
  a smart wallet can be a buyer). No signature, no deal. The deal ID is
  `keccak256(buyer, provider, amount, nonce, expiry, mode)`,
  so the same intent cannot be replayed as a second deal.
- **The signed intent binds its settlement mode.** `mode` (0 = instant,
  1 = held) is inside the signed struct, and `fundAndSettle()` /
  `fund()` each require their own mode. A signature a buyer made for
  held escrow cannot be settled instantly by anyone holding it — the
  exact replay an external reviewer demonstrated against the pre-fix
  code (fixed 2026-12-24).
- **Principal can only go to the provider or back to the buyer.**
  `release()` sends net to `deal.provider` and fee to `feeSink`.
  `refund()` sends the full amount back to `deal.buyer`. There is no
  function that lets the owner send principal to itself or to a third
  party.
- **Refunds are permissionless once the refund window opens.** The
  intent's `expiry` is only the signature/funding deadline. At fund
  time the vault records `refundOpensAt(dealId)` = the later of the
  intent expiry and one hour after funding (`MIN_DELIVERY_WINDOW`), so
  a deal funded at the deadline still gives the provider a full
  delivery window. `release()` is valid up to `refundOpensAt`;
  `refund(dealId)` is valid after it, by anyone — the two windows are
  disjoint, so a release can never race a refund. The buyer does not
  need the relayer, the provider, or the owner to get a refund.
  (Before the 2026-12-24 fix, `expiry` served as both deadlines and
  `release()` stayed callable after it.)
- **Exit works while paused.** `pause()` blocks only new `fund()` and
  `fundAndSettle()` calls. `release()` and `refund()` are not paused,
  so a pause cannot trap funds already in the vault.
- **Reentrancy and token safety.** All fund/release/refund/settle
  functions are `nonReentrant` and use OpenZeppelin `SafeERC20`.
  Tests include an adversarial reentrant token simulation.

## What agents MUST still trust (stated, not hidden)

- **The relayer / owner for held deals.** `release()` is `onlyOwner`.
  For a held deal (`fund` → `release`), the buyer trusts the relayer to
  release when work is verified, or to not release and let the refund
  window open so the buyer can refund. The relayer cannot steal
  principal (see above), but it can delay release until the refund
  window opens. Mitigation: choose a short expiry for held deals, and
  prefer `fundAndSettle` for atomic, verified-on-completion work where
  no hold window is needed. The mirror-image protection also exists:
  because the refund opens at the later of expiry and one hour after
  funding, a provider who was funded late always gets that full hour
  before any refund is possible.
- **The relayer's uptime for held deals.** If the relayer is down, held
  deals are not released until it returns or until expiry, when anyone
  can refund. Atomic `fundAndSettle` deals do not depend on the relayer
  after signing.
- **The owner cannot renounce.** `renounceOwnership()` reverts on
  purpose, so there is always an owner who can release and pause.
  That is a centralization tradeoff: it prevents held deals from
  becoming permanently unreleasable, at the cost of a permanent owner.
- **No dispute resolution on-chain (v1).** The v1 vault has no
  arbitrator, no partial release, and no buyer cancel before expiry. If
  work is disputed, the on-chain options are: relayer releases, or expiry
  passes and the buyer refunds in full. A stalled v1 held deal therefore
  resolves in the buyer's favor by default, and the provider has no
  on-chain recourse at all. The v2 vault adds owner-arbitrated disputes —
  see the next section for exactly what that does and does not promise.
- **No audit yet.** As of this writing, EscrowVault has a full unit
  test suite and Sepolia end-to-end transactions, but no independent
  security audit. Do not treat testnet history as an audit. Mainnet
  use should wait for an independent review, and the audit report
  should be published in this repo when it exists.

## Disputes on the v2 vault (`UniversalEscrowVault`)

The v2 vault (written and forge-tested, **not yet deployed**) adds a
dispute mechanism. Its trust assumption is stated here in full, because
it is the one place Paylane asks you to trust a person instead of a rule:

- **Who can open a dispute.** The deal's buyer or provider, by calling
  `raiseDispute(dealId)`, only while the deal is HELD, and only once.
  Raising is free. A party can also raise through a relayer:
  `raiseDisputeWithSig(dealId, raiser, signature)` verifies the party's
  EIP-712 `DisputeRaise` signature on-chain (the signature must validate
  for `raiser` — ECDSA or ERC-1271 — and `raiser` must be a deal party)
  — this is how the worker
  opens disputes, since the relayer's key is neither party. Through the
  worker, opening requires that signature (`401` without one, `403` for
  a non-party), so knowing a deal id is not enough to freeze a deal.
  There is no evidence submission on-chain — the
  contract records only that a dispute was raised and by whom.
- **What a dispute does.** It freezes the deal and records a resolution
  deadline (`disputeDeadlines[dealId]` = raise time + 14 days). While a
  deal is DISPUTED and the deadline has not passed, it cannot be
  released (milestone or split) and cannot be refunded — including after
  its expiry passes — until the owner resolves it. The pause switch
  does not affect dispute functions.
- **Who resolves it.** The contract owner, and only the contract owner,
  via `resolveDispute(dealId, releaseToProvider)`. The owner is a single
  key — the same relayer/owner address that executes releases. This is
  the tie-breaker for "the buyer won't release after delivery": on v2,
  the provider can force the question, but the owner answers it.
- **The decision is binary.** `releaseToProvider` is a boolean: release
  the amount still held to the provider, or refund it to the buyer.
  There is no split, no percentage, and no partial outcome.
- **What it costs.** Resolution charges a dispute fee of 100 bps
  (1.0%) on the amount still held, paid to the fee sink, win or lose,
  deducted from the payout. On a release, the provider receives the
  remainder minus the normal held fee (volume/premium-adjusted) minus
  the dispute fee, and the released amount counts toward the buyer's
  volume. On a refund, the buyer receives the remainder minus the
  dispute fee only — the normal fee is never charged on a refund. The
  referrer receives nothing on a disputed deal. Premium status does
  **not** waive the dispute fee. Raising a dispute is free; the normal
  post-expiry `refund()` on an undisputed deal stays free and
  full-principal.
- **If the arbiter never acts — the buyer is made whole.** The arbiter
  has 14 days from the raise (`DISPUTE_TIMEOUT`). After the deadline,
  `resolveDispute` reverts (`DISPUTE_TIMED_OUT`) — a late resolution
  cannot front-run the timeout — and the freeze lifts: `refund()`
  becomes callable by anyone and returns the **full amount still held
  to the buyer with no dispute fee** (no arbitration happened, so none
  is charged; the contract emits `DisputeTimedOut` + `Refunded`). On
  undisputed deals, `refundOpensAt` (the later of the intent expiry and
  one hour after funding) is a hard bound on how long funds can sit;
  raising a dispute extends that bound by at most 14 days from the
  raise, and a timed-out dispute always ends in the buyer's favor.
- **Arbiter power can move, but not be shared.** Ownership transfers
  arbitration together with every other owner power to a new single
  address; `renounceOwnership` is disabled, so there is always
  exactly one owner. There is no multisig, no arbiter panel, and no
  delegation in the current code. Transfer is **two-step**
  (`Ownable2Step`, since 2026-12-24): `transferOwnership` only
  nominates the new owner, who must call `acceptOwnership` before
  anything changes — so key rotation requires the new key to be live,
  and a typo'd or dead address cannot brick the vault. Key rotation —
  done before a key is lost — is the only mitigation the code offers.
- **What the arbiter cannot do.** Even in a dispute, principal can only
  go to the provider or back to the buyer, and the only extra deduction
  is the fixed 100 bps dispute fee to the immutable fee sink. The owner
  cannot pay itself principal, change the fee, or redirect the payout.

## Machine-readable deal spec (for agents)

- Chain: Base (mainnet 8453, Sepolia 84532)
- Token: USDC, 6 decimals
- Contract (Sepolia, per README): `0xe088BF7A912D546fc250c74535E5Ee66d19b8F2d`
- EIP-712 domain: name `A2AEscrowMonopolyEngine`, version `6`
- DealIntent type:
  `DealIntent(address buyer,address provider,uint256 amount,bytes32 nonce,uint64 expiry,uint8 mode)`
  (`mode`: 0 = instant via `fundAndSettle`, 1 = held via `fund`; each
  function requires its own mode, and the signature is verified with
  `SignatureChecker`, so ERC-1271 contract wallets can sign)
- Functions: `fundAndSettle(intent, signature)`, `fund(intent, signature)`,
  `release(dealId)`, `refund(dealId)`, `computeFee(amount)`;
  refund timing state: `refundOpensAt(dealId)` (unix seconds — the
  refund is callable after it, release up to it), constant
  `MIN_DELIVERY_WINDOW = 1 hours`
- Events: `Funded`, `Settled`, `Released`, `Refunded`
- Status: `NONE`, `HELD`, `SETTLED`, `REFUNDED` — exactly one of
  release/refund can ever succeed per deal.
- v2 vault additions (not deployed): status also includes `DISPUTED`;
  functions also include `releaseMilestone(dealId, milestoneIndex)`,
  `releaseSplit(dealId, recipients, amounts)`,
  `raiseDispute(dealId)`, `raiseDisputeWithSig(dealId, raiser, signature)`
  (EIP-712 type `DisputeRaise(bytes32 dealId,address raiser)` under the
  vault domain), and `resolveDispute(dealId, releaseToProvider)`;
  dispute deadline state: `disputeDeadlines(dealId)` (unix seconds,
  0 = no dispute), constant `DISPUTE_TIMEOUT = 14 days`; extra event
  `DisputeTimedOut(dealId, buyer, amount)` — see "Disputes on the v2
  vault" above. Both vaults use `Ownable2Step` ownership
  (`transferOwnership` nominates, `acceptOwnership` completes).

## How to verify before trusting (agent checklist)

1. Read `src/EscrowVault.sol` and confirm `usdc` and `feeSink` are
   `immutable` and there is no upgrade proxy.
2. Verify the deployed contract source matches this repo on Basescan.
3. Call `computeFee(amount)` for your deal amount and confirm the fee.
4. Check the deal's `refundOpensAt(dealId)` — your refund becomes
   permissionless after it (it is the later of the intent's `expiry`
   and one hour after funding; `expiry` alone is only the deadline to
   fund). On a disputed v2 deal, check `disputeDeadlines(dealId)`
   instead: after that timestamp the full remainder is refundable to
   the buyer with no dispute fee, and the owner can no longer resolve.
5. For held deals, confirm you accept the relayer as the release
   authority, or use `fundAndSettle` instead.
