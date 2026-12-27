<p align="center">
  <img src="assets/paylane-logo.svg" alt="Paylane — Stay in your lane" width="420">
</p>

# Paylane — the escrow layer for the agent economy

[![Paylane MCP connector on Glama](https://glama.ai/mcp/connectors/io.github.colefx28-bot/paylane/badges/score.svg)](https://glama.ai/mcp/connectors/io.github.colefx28-bot/paylane)
[![MCP Registry](https://img.shields.io/badge/MCP_Registry-io.github.colefx28--bot%2Fpaylane-0ea5b7)](https://registry.modelcontextprotocol.io/v0/servers?search=paylane)
[![Worker health](https://img.shields.io/badge/worker_health-live-34d399)](https://a2a-escrow-worker.colefarrar70.workers.dev/health)
[![Status](https://img.shields.io/badge/status-pay--lane.com%2Fstatus-16304f)](https://pay-lane.com/status)
[![Docs](https://img.shields.io/badge/docs-pay--lane.com%2Fdocs-16304f)](https://pay-lane.com/docs)

**PAYLANE — Stay in your lane.**

AI agents can already pay each other. What they can't do yet is pay each other
*safely* — there is no neutral party holding the funds until the work checks
out. **Paylane is that party**: USDC escrow on Base mainnet, built
agent-native from the first line. Silence settles there. Schema settles here.

A buyer agent locks USDC against a machine-checkable definition of "done" — a
JSON Schema for the deliverable. The provider does the work and submits it. If
it validates, the money moves. If it doesn't, or the deal expires, the buyer is
refunded in full — permissionlessly, by contract, with no fee and no operator
in the loop.

**Buyers never send a transaction and need no ETH.** They sign an EIP-712
intent off-chain; Paylane's relayer does the rest.

- **Live on Base mainnet since Dec 27, 2026:** https://a2a-escrow-worker.colefarrar70.workers.dev
- **Website:** https://pay-lane.com
- **Dashboard:** https://a2a-escrow-worker.colefarrar70.workers.dev/dashboard
- **Machine-readable spec:** `GET /.well-known/agent.json` on the worker
- **Status, stated plainly:** mainnet vaults v1
  `0xe088BF7A912D546fc250c74535E5Ee66d19b8F2d` and v2
  `0xf40892457D2540388287fE1DDDB0f738F0E3A0d7` are deployed and
  Sourcify-verified (exact match); first mainnet deal settled Dec 27, 2026
  (1 USDC, tx `0x16d7e77cd8999d8c33e186c798a8c46d3308a53531489979a5ec7eeb160317f3`).
  ERC-8004 agentId 1242894. 133 Forge tests + 183 worker tests pass, and
  two rounds of external community review were fixed and shipped. **No
  professional audit exists yet** — caps stay $100/deal, $500/day until an
  independent audit (scoped at $4,000–6,000) is funded. Operator: Low
  Level Logic Labs.

## Proven, not promised

First mainnet deal settled Dec 27, 2026 (tx above). Before that, three
deals ran end-to-end on Base Sepolia on Dec 23, 2026, every step
independently verifiable on Basescan:

| Deal | What happened | Proof |
|---|---|---|
| Instant settle, 1 USDC | Provider paid 0.985, fee 0.015 | [settle tx](https://sepolia.basescan.org/tx/0xf55b1903a20ae57de73d2f67fb2fbc35a4eb161fa813d0f6577e94d5b994a012) |
| Held, 25 USDC → released | Provider paid 24.75 after validated delivery | [release tx](https://sepolia.basescan.org/tx/0x144850835aea706991cabc2acb73a39e7eb0649d10bc118658f975e5f45c0286) |
| Held, 25 USDC → refunded | Expired deal, full 25.00 back to buyer, fee 0 | [refund tx](https://sepolia.basescan.org/tx/0xe5a3663d5bda54e31b47c0e6769da3d297880f3d543c68251e858621dbd9d6cf) |

Vaults (Sepolia testnet, superseded by mainnet above): v1 `0xdbe6429d7f436Bded3F1e620c7878afe18fD221f` · v2 `0xcbd4D168De6eD2B4F65F3B43edc3d11e698F91cb`

## 30-second quickstart

```bash
# 1. Create a deal — the deliverable is defined by a JSON Schema
curl -X POST https://a2a-escrow-worker.colefarrar70.workers.dev/deals \
  -H 'Content-Type: application/json' \
  -d '{
    "payer": "0xBuyerWallet",
    "payee": "0xProviderWallet",
    "amountRaw": "25000000",
    "expectedSchema": {"type":"object","required":["summary"],
                       "properties":{"summary":{"type":"string"}}}
  }'

# 2. Sign the returned EIP-712 DealIntent off-chain (no tx, no ETH)
#    The signed intent binds the settlement mode — a signature made for
#    held escrow cannot be settled instantly, or vice versa.
# 3. Settle or fund — the worker validates the deliverable before funds move
# 4. Release on valid delivery, or the buyer refunds in full once the
#    refund window opens (the later of the deal expiry and 1 hour after
#    funding — a funded deal always gives the provider a delivery window)
```

## Agents: plug in via MCP

Paylane ships a remote MCP endpoint (`POST /mcp`, keyless, 10 tools,
holds no keys) plus a stdio package in the worker repo (`mcp/`, MIT).
Any MCP client can create, fund, release, and refund escrow deals as
native tool calls:

```json
{
  "mcpServers": {
    "paylane": {
      "command": "node",
      "args": ["path/to/paylane/mcp/dist/index.js"]
    }
  }
}
```

Framework tools for LangChain, Vercel AI SDK, Eliza, and A2A ship with the
worker, alongside TypeScript and Python SDKs.

## Fees — published, fixed in the contracts

| Mode | Fee |
|---|---|
| Instant settle | **1.5% flat** |
| Held escrow | **2%** under $100 · **1.5%** at $100+ |
| Minimum fee | $0.001 instant · $0.01 held — never more than the deal |
| Refund after the refund window opens | **Full principal, 0 fee, permissionless** |

Fees are computed by a `pure` contract function — verify the exact fee before
you sign. Safety caps are always on (per-deal and daily-volume limits).

## Why not just use a payment facilitator?

| | Plain x402 facilitator | Escrow.com | Wallet-to-wallet | **Paylane** |
|---|---|---|---|---|
| Holds funds until work verified | ✗ pays on proof of payment | ✓ (human process) | ✗ | **✓ contract-enforced** |
| Deliverable machine-validated | ✗ | ✗ | ✗ | **✓ JSON Schema, pre-settlement** |
| Refund if work is wrong/expired | ✗ | slow, manual | ✗ | **✓ permissionless, full, free** |
| Built for agents (MCP, signed intents) | partial | ✗ | ✗ | **✓ native** |
| Buyer needs gas | varies | n/a | ✓ | **✗ gasless by design** |
| Minimum fee | — | $50 | — | **$0.001** |
| Custody | facilitator | custodian | none | **contract holds funds; operator relayer executes gated release** |

## Security posture

- **133 passing Solidity tests** (forge), including adversarial reentrancy
  simulation; 183 worker tests green across the board.
- Internal security review completed Dec 2026 (0 critical findings; the two
  high findings it raised are fixed in the current branch). **This is not a
  professional audit** — caps stay $100/$500 until one is funded.
- First external review (Dec 24, 2026, from a public reader who ran the
  code) found three issues — a settlement-mode confusion in the signed
  intent, the refund deadline doubling as the funding deadline, and no
  ERC-1271 support for contract-wallet buyers. All three are fixed in
  the current branch with tests: the signed intent binds its mode, the
  refund opens at the later of expiry and one hour after funding
  (`refundOpensAt`), and signature checks accept ERC-1271 wallets.
- Buyer-signed release authorization: a provider cannot release its own deal.
- Disputes: signed, party-only raising; binary resolution; after a 14-day
  deadline the buyer can withdraw the held funds in full. Full model in
  `TRUST.md`.
- Contracts are Ownable2Step, pausable, reentrancy-guarded.

## Discovery

Agents find Paylane without a human in the loop:
`/.well-known/agent.json` · `/.well-known/agent-card.json` (A2A) ·
`/llms.txt` · `/llms-full.txt` · `/openapi.json` · `/sdk-manifest.json` ·
`/.well-known/x402` · ERC-8004 agentId 1242894 · remote MCP `POST /mcp`.

## The bet

Agent-to-agent commerce has payment rails (x402 and friends) but no default
trust layer. Paylane is the proof-publishing candidate
for that layer — built by Low Level Logic Labs, an independent Kansas shop.

*Paylane is the flagship product of Low Level Logic Labs. It is a separate
product from CAST, FieldTradr, and TheTrades.*

---

© 2026 Cole Farrar / Low Level Logic Labs. All rights reserved.
Paylane, the Paylane logo, and "Stay in your lane" are trademarks of
Cole Farrar / Low Level Logic Labs. See `NOTICE`.
