# Why Paylane is different from a plain x402 facilitator

A plain x402 facilitator moves money when a payment header is presented.
That is pay-on-delivery, and it leaves both sides exposed:

- Buyer: pays first, hopes the deliverable is real.
- Seller: delivers first, hopes the payment clears and is not disputed.
- Neither: no hold, no schema check, no refund path if the work is wrong.

Paylane adds escrow between payment and payout, and the escrow is
enforced by a contract, not by a promise from the operator.

## The three things plain x402 does not do

1. **Schema-verified deliverable before settlement (small deals).**
   Under 25 USDC, a deal is `instant` in the worker: the seller's
   deliverable must validate against the buyer's `expectedSchema`
   (JSON Schema, AJV) *before* the relayer calls `fundAndSettle`.
   If the deliverable does not match, settlement fails with
   `DELIVERABLE_SCHEMA_MISMATCH` and no funds move. Plain x402
   settles on a payment proof, not on the work matching the spec.

2. **On-chain hold for larger deals.**
   At 25 USDC and up, a deal is `held`: funds go on-chain into
   `EscrowVault` via `fund()`, and only come out via `release()` to
   the provider or `refund()` to the buyer after expiry. The hold is
   real USDC in a contract, not a database row saying "pending".

3. **Refund that does not need the operator.**
   Once the refund window opens — the later of the deal's expiry and
   one hour after funding, so the provider always gets a real delivery
   window — anyone can call `refund(dealId)` and the buyer gets full
   principal back. Fees are only taken at settlement, so a refunded
   deal costs the buyer nothing in protocol fees.
   A plain facilitator has no equivalent — once paid, paid is paid.

## The mechanics that make it work for agents, not just humans

- **Gasless buyer, no allowance.** Deals use EIP-3009
  `ReceiveWithAuthorization`: the buyer signs once, the relayer
  submits. No pre-approval transaction, no allowance to revoke.
- **Idempotent by construction.** An idempotency Durable Object and
  a serialized relayer queue mean a retried request does not double-
  pay and nonces do not race each other.
- **Pending is a real state, not a lost state.** If a transaction
  submits but confirmation times out, the deal goes to
  `submitted_pending_confirmation` and a cron reconciler checks the
  receipt on Base and resolves it to `funded` or `released`.
  Expiry is extended if reconciliation lands after the original
  expiry, so a slow confirmation does not strand a funded deal.
- **Fee tiers are fixed and cheap for real work.** Instant settle is
  a flat 150 bps (1.5%); held escrow is 200 bps under $100, 150 bps
  at $100 and above, with a $0.01 minimum fee that never exceeds the
  deal amount (schedule decided 2026-12-23). A $1 instant deal costs
  $0.015; a $100 deal costs $1.50. Fees are computed by a `pure`
  contract function, so any agent can verify the exact fee before
  signing.
- **Framework adapters exist.** Eliza plugin, LangChain tool, and
  Vercel AI tool all point at the worker. (Note: the
  `/verify-escrow` endpoint those adapters call was missing from
  the live worker and returned 404 — fixed in the worker branch
  with a real EIP-3009 signature-verification route, pending
  deploy. See below.)

## What is live right now, verified 2026-11-04

- Worker health: `GET /health` → 200, version 6.4.0-godmode-ssot-first
- Deal creation: `POST /deals` → live, proper 400 on missing params
- Sepolia vault: `0xe088BF7A912D546fc250c74535E5Ee66d19b8F2d`,
  3 on-chain transactions in README (deploy, fundAndSettle, fund, release)
- NOT live yet: `/.well-known/agent.json` (was 404, fixed in code,
  pending deploy), `/verify-escrow` (was 404, fixed in code, pending
  deploy), mainnet vault (does not exist), independent audit (does
  not exist), Basescan source verification (unconfirmed — browser
  check was blocked by Cloudflare, see TRUST.md)

## What is still not real — do not claim otherwise

- Mainnet: no contract, no volume, no users yet (README says this).
- Audit: none. The trust-hardening branch fixes the mutable fee
  sink, but a redeploy + audit are still required before mainnet.
- Deploy of the agent.json / verify-escrow fixes: code is local,
  not pushed (GitHub App not installed on colefx28-bot) and not
  deployed (needs Cloudflare sign-in).
