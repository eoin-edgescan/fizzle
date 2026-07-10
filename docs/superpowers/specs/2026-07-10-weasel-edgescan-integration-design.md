# Fizzle ↔ Weasel / Edgescan Data-Sharing Architecture

**Date:** 2026-07-10
**Status:** Design approved, pending spec review
**Scope:** How Fizzle shares data with Weasel and the Edgescan platform. Covers all
four integration seams (⓪–④); write-back to Weasel (seam ④) is **designed now,
built in phase 2**.

---

## 1. Context

**Fizzle** is a new AI-backed pentesting application. It reuses the agent-harness
pattern proven in **legwork**: an Orchestrator drives a Team Lead/Planner, which emits
a code-queued task list; each task launches the correct coordinator agent (Recon
first) over parallel sub-agents; all agents share a knowledge store (RAG) reachable
only through MCP. Findings and reasoning accumulate in the RAG and are composed into a
report.

Fizzle does not re-implement crawling or DAST checks. Those already exist:

- **Weasel** (Rails + Sidekiq) is the DAST scanner and the ground-truth store for a
  *fresh* scan: crawl surface (`SitemapEntry`, `Request`/`Response`, injection points),
  session/auth state (`Cookie`, `Token`, `BrowserStorageItem`, `AuthenticationAttempt`),
  scan config (throttle, scope, auth mode, depth on `Scan`/`ScanTask`), and findings
  (`Vulnerability` → `Definition`). It already has an `mcp/` directory.
- **Edgescan platform** stores the *durable, cross-assessment* map of an asset — the
  webapp sitemap, locations, and prior findings accumulated over many assessments.
  Reachable today via the existing `edge-cli` MCP server, a generic OpenAPI wrapper
  over the Edgescan API (`api_call` with operationIds such as `getAsset` / sitemap).

LLMs add value Weasel's checks cannot: deobfuscating code, reasoning over business
logic, and finding IDOR. Fizzle's job is to spend LLM budget on *reasoning over an
already-mapped surface*, not on re-discovering it.

## 2. Key decisions

| Decision | Choice |
|---|---|
| Coupling | Separate services. Weasel/Edgescan expose interfaces; Fizzle owns all agent state and its own RAG. |
| Flow | Snapshot-read at kickoff · live delta queries mid-run · findings written back to Weasel. |
| Data home | Weasel + Edgescan data ingested into Fizzle's RAG at engagement start (snapshot); sources queried live only for deltas. |
| RAG type | Structured SQLite + FTS5, reachable only via MCP (legwork's proven pattern — no embeddings, no second API key). |
| Edgescan role | **Read-only** kickoff seed. |
| Write-back target | **Weasel only** (not Edgescan). |
| Transport | REST bulk export for the Weasel snapshot; MCP tools for agent-time live reads and finding write-back; existing `edge-cli` MCP for the Edgescan seed. |

## 3. Topology

```
⓪ EDGESCAN platform ──(edge-cli MCP: api_call getAsset/sitemap)──┐
   durable sitemap · locations · prior findings   [read-only]    │
                                                                  ▼
① WEASEL REST export ────────────────────────────▶  Ingestion Job (multi-source, code)
   fresh crawl · scan config · vulns                              │
                                                                  ▼   ② normalize + dedup
                                               RAG (SQLite + FTS5, via MCP)
                                                                  │
   ③ live delta MCP (Weasel) ◀───────────────── agents ───────────┘
   ④ finding write-back ──▶ Weasel Vulnerability   [phase 2]
```

Weasel stays the authoritative store for a scan; Edgescan for the asset's history;
Fizzle owns all agent state, reasoning, and its RAG. Findings are the only data that
flows back, and only to Weasel.

## 4. The seams

### Seam ⓪ — Edgescan seed (read-only)

At engagement kickoff the Ingestion Job calls the existing `edge-cli` MCP
(`api_call`, e.g. `getAsset` / asset sitemap) to pull the asset's durable map:
historical endpoints, params, locations, and prior findings. No Edgescan-side build is
required. This is a code-driven step, not an agent.

### Seam ① — Weasel bulk export

A new versioned, read-only, scan-scoped export endpoint on Weasel:

```
GET /api/scans/:weaver_id/export   →   streamed/paginated bundle
```

Built from Weasel's existing serializers (`body_serializer`, `header_serializer`,
`status_serializer`). Four record streams:

- **surface** — `SitemapEntry` + `Request`/`Response` (url, method, params, status,
  content-type, body, response headers).
- **session/auth** — `Cookie`, `Token`, `BrowserStorageItem`, `AuthenticationAttempt`
  (values redacted; presence flags retained).
- **scan config** — throttle, scope rules, auth mode, depth — so the Planner plans
  *within the same guardrails Weasel used*.
- **findings** — existing `Vulnerability` + `Definition`, so agents **enrich** rather
  than re-discover.

MCP is deliberately not used for the bulk dump (it is a per-call agent tool, a poor fit
for thousands of records).

### Seam ② — Ingestion + reconciliation into the RAG

A deterministic `Ingestion::Job` (code, matching the board's "queued by code") pulls
both sources at kickoff, normalizes each record, and writes it into the RAG. This is
the concrete answer to the board's **"Weasel Sitemap in?"** annotation — data enters
here, once, as indexed rows.

- **Reconciliation:** the same URL appears in both Edgescan and Weasel. The normalizer
  merges by canonical `(method, url, param-shape)` into one surface node that **keeps
  both provenance pointers**. An agent then sees, on a single node, *"seen by: edgescan
  (prior) + weasel (this crawl)"*, plus **gap-only nodes flagged for the Planner**
  (e.g. an endpoint Edgescan knows but Weasel did not crawl this time — a prime target).
- **Idempotency:** keyed on `(weaver_id, source, source_type, source_id)` so re-runs and
  resumes do not duplicate.

### Seam ③ — Live delta queries (mid-run)

Agents work against the snapshot, but when the RAG lacks something an agent needs
(e.g. a response body not ingested), an **MCP tool on Weasel** fetches it live by id.
The escape hatch, not the main path — keeps ingestion light while preserving full
fidelity on demand.

### Seam ④ — Finding write-back (phase 2)

Agents write findings into the RAG (`kind = finding`, citing the `source_id`s they
reasoned over). A deterministic `WriteBack::Job` then syncs **confirmed** findings back
to Weasel as `Vulnerability` records via a new Weasel write tool (MCP or REST).

**Required Weasel-side change** (the one place Fizzle forces a change inside Weasel):
Weasel's `Vulnerability` requires `definition` + `scan_task` + request linkage via
`scan_events`; an LLM finding has none natively. Weasel needs an **external-findings
intake** that:

- accepts a finding keyed to an existing `Request`/`Response` id (which the agent
  already cited),
- attaches it to a new **AI-discovered `Definition` family** (e.g. `ai_idor`,
  `ai_logic_flaw`, with check_name / description / remediation), and
- creates a synthetic `ScanTask` (or a nullable-task finding path) so Weasel remains the
  single reporting source of truth.

Designed now; implemented after ingestion + agent reasoning work end to end.

## 5. RAG schema (SQLite + FTS5, via MCP only)

One `rag_record` table; FTS5 over the text columns; structured columns for exact
filters. MCP tools mirror legwork: `rag_search`, `rag_get`, `rag_write`.

| column | purpose |
|---|---|
| `kind` | `surface` · `finding` · `hypothesis` · `reasoning` |
| `source` | `edgescan` · `weasel` · `agent` |
| `source_type`, `source_id` | origin record key (edgescan asset/location id, weasel request id; null for agent-generated) |
| `url`, `method`, `param`, `status`, `content_type` | structured filters (`method = POST AND url LIKE '/api/%'`) |
| `provenance` | merged pointers when reconciled across sources (seam ②) |
| `text` | FTS5-indexed body / JS / summary |

The `source` + `source_type/source_id` triple is the backbone of the integration:
every hypothesis and finding cites the real record it reasoned over, across all three
sources. That same citation key is what makes reconciliation (②) and write-back (④)
possible.

## 6. How the agent harness consumes it

The legwork harness carries over almost unchanged; only what the agents *see* changes.

- **Team Lead/Planner** triages the ingested, reconciled surface (the board's "triages
  the surfaces… depth, total etc. to limit scope") and emits the task list. Because scan
  config was ingested, it plans within Weasel's original scope; because Edgescan history
  was ingested, it can prioritize coverage gaps.
- **Recon Coordinator + sub-agents** `rag_search` the snapshot instead of running curl
  probes — the surface is already mapped, so LLM budget goes to reasoning (IDOR,
  deobfuscation).
- **Playbooks** (the board's `idor_hunt`, `needs recon`) become task templates gated on
  the relevant ingested data being present.
- **Live delta MCP** (seam ③) is the fidelity escape hatch when the snapshot is thin.

## 7. Boundaries & isolation

- **Ingestion::Job** — code, not agents. Owns seams ⓪–②. Input: `weaver_id` + Edgescan
  asset ref. Output: populated RAG. Depends on the Weasel export contract and `edge-cli`
  MCP. Independently testable with faked source bundles.
- **RAG (+ MCP server)** — the only agent-facing data interface. Consumers depend on the
  MCP tool contract, not the schema.
- **WriteBack::Job** — code, not agents. Owns seam ④. Input: confirmed RAG findings.
  Output: Weasel `Vulnerability` records. Depends on the Weasel external-findings intake.
- **Weasel changes** are additive and isolated: one export endpoint (①), one live-delta
  MCP tool (③), one external-findings intake + AI `Definition` family (④). None touch
  Weasel's existing scan flow.

## 8. Testing

- Ingestion + reconciliation tested against **faked Weasel export bundles and faked
  Edgescan `api_call` responses** — including the overlap/dedup and gap-only cases — with
  no network, mirroring legwork's injected-client approach.
- RAG MCP tools tested via their tool contract (`rag_search`/`get`/`write`).
- Write-back tested against a faked Weasel intake, asserting the finding→`Vulnerability`
  mapping (AI `Definition`, request linkage, synthetic `ScanTask`).
- The agent harness itself is inherited from legwork and already covered there.

## 9. Phasing

1. **Phase 1 — data in (seams ⓪–③).** Edgescan seed + Weasel export + ingestion/dedup
   into the RAG + live delta. Agents reason over the snapshot; findings live in Fizzle's
   report.
2. **Phase 2 — write-back (seam ④).** Weasel external-findings intake + AI `Definition`
   family + `WriteBack::Job`, making Weasel the single reporting source of truth.

## 10. Open items for implementation planning

- Exact shape of the Weasel export bundle (record fields, pagination/streaming, redaction
  rules for auth values).
- The Edgescan operationId(s) that return the asset sitemap, and their response mapping.
- Canonicalization rule for reconciliation (how strictly `(method, url, param-shape)`
  matches across sources).
- Whether live delta (③) is one generic `weasel_fetch(type, id)` MCP tool or several
  typed tools.
