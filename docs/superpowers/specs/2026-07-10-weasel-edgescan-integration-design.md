# Fizzle ↔ Weasel / Edgescan Data-Sharing Architecture

**Date:** 2026-07-10
**Status:** Design approved after spec review
**Scope:** How Fizzle shares data with Weasel and the Edgescan platform. Covers all
five integration seams (⓪–④); write-back to Weasel (seam ④) is **designed now,
built in phase 2**. The downstream human-approval interface is separate and out of
scope.

---

## 1. Context

**Fizzle** is a new AI-backed pentesting application. It reuses the agent-harness
pattern proven in **legwork**: an Orchestrator drives a Team Lead/Planner, which emits
a code-queued task list; each task launches the correct coordinator agent (Recon
first) over parallel sub-agents. All agents share an engagement knowledge store (RAG)
whose source data is reachable only through the RAG MCP. Findings, evidence, and
reasoning accumulate in that RAG and are composed into a report.

Fizzle does not re-implement crawling or existing DAST checks. Those already exist:

- **Weasel** (Rails + Sidekiq) is the DAST scanner and the ground-truth store for the
  current scan: crawl surface (`SitemapEntry`, `Request`/`Response`, injection points),
  session/auth state (`Cookie`, `Token`, `BrowserStorageItem`,
  `AuthenticationAttempt`), scan config (throttle, authorized scope, allowed methods,
  auth mode, depth on `Scan`/`ScanTask`), and findings (`Vulnerability` →
  `Definition`). It already has an `mcp/` directory.
- **Edgescan platform** stores the durable, cross-assessment map of an asset — the
  webapp sitemap, locations, and prior findings accumulated over many assessments.
  It is reachable through the existing `edge-cli` MCP server, a generic OpenAPI
  wrapper over the Edgescan API (`api_call` with operationIds such as `getAsset` and
  the asset sitemap operation).

LLMs add value Weasel's checks cannot: deobfuscating code, reasoning over business
logic, and finding IDOR. Fizzle spends most of its LLM budget reasoning over an
already-mapped surface, but agents may also send active HTTP requests through `curl`
to reproduce hypotheses. Those requests are policy-checked and captured as evidence.

An engagement is keyed by a single explicit **`scan_id`**. That identifier selects
the Weasel scan and its corresponding Edgescan asset context.

## 2. Key decisions

| Decision | Choice |
|---|---|
| Coupling | Separate services. Weasel/Edgescan expose interfaces; Fizzle owns agent state and its RAG. |
| Engagement identity | One explicit `scan_id`, identifying both the Weasel scan and Edgescan asset context. |
| Flow | One-time Edgescan seed · continuous cursor-based Weasel import · persisted live hydration · agent HTTP evidence capture · phase-2 finding write-back. |
| Import lifetime | Weasel polling starts while crawling/scanning is in progress and remains active until the Fizzle engagement is closed, even after Weasel reports completion. |
| Data home | One isolated SQLite + FTS5 database per engagement. Edgescan/Weasel observations and agent evidence are stored with explicit provenance. |
| Agent data interface | The RAG MCP is the only agent-facing interface to source data. It proxies and persists any live Weasel hydration. |
| Active testing | Phase 1: agents use `curl`, with a Claude hook enforcing Weasel's authorized host/path scope, allowed HTTP methods, and throttle before a request is sent. Phase 2 upgrades this to the `weasel_request` MCP tool (server-side scope enforcement + authenticated testing) — see [`2026-07-10-weasel-request-mcp-tool-design.md`](2026-07-10-weasel-request-mcp-tool-design.md). |
| Active-test authentication | Deferred in phase 1 (Fizzle does not supply or retrieve credentials for agent requests). Revisited in phase 2 when `weasel_request` supplies an authenticated session via Weasel's middleware. |
| Edgescan role | Read-only, one-time seed at engagement start. |
| Confirmation | A finding is confirmed when an agent successfully reproduces it. Downstream human approval is handled through a separate interface and is out of scope here. |
| Write-back target | Weasel only (not Edgescan), implemented in phase 2. Existing findings are linked and enriched rather than duplicated. |
| Transport | Versioned REST cursor export for Weasel import; the existing `edge-cli` MCP for the Edgescan seed; the RAG MCP for all agent source-data access. |

## 3. Topology

```text
⓪ EDGESCAN platform ──(edge-cli MCP, once)──────────────────────┐
   durable sitemap · locations · prior findings   [read-only]   │
                                                                 ▼
① WEASEL cursor export ──(poll for engagement lifetime)──▶ Ingestion pipeline
   fresh crawl · config · findings                             │
                                                                ▼  ② normalize + reconcile
                                             engagement RAG (SQLite + FTS5)
                                                        ▲       │
                                                        │       ▼
                                      captured evidence │   agents via RAG MCP only
                                                        │       │
 target ◀── policy-checked curl ◀── agents ─────────────┘       │
                                                                │ ③ live hydration proxy
                                                        WEASEL ◀┘

④ reproduced findings ──(phase 2)──▶ Weasel Vulnerability / enrichment
```

Weasel stays authoritative for the current scan and for the customer-authorized
testing boundary. Edgescan stays authoritative for the asset's history. Fizzle owns
the engagement's agent state, task state, reasoning, evidence, and isolated RAG.

## 4. The seams

### Seam ⓪ — Edgescan seed (read-only)

At engagement start, the ingestion pipeline uses the existing `edge-cli` MCP to pull
the durable map for the asset identified by `scan_id`: historical endpoints, params,
locations, and prior findings. This is a deterministic code-driven step, not an agent
task, and runs once per engagement. No Edgescan-side build or periodic refresh is
required.

Historical endpoints outside Weasel's current authorized boundary are retained as
context but are marked **context-only**. The Planner must not create active-test tasks
for them, and the outbound-request hook must block requests to them. Historical gaps
inside the authorized boundary remain eligible for triage and testing.

### Seam ① — Continuous Weasel cursor export

Weasel exposes a new versioned, read-only, scan-scoped export endpoint:

```http
GET /api/scans/:scan_id/export?cursor=<opaque>&limit=<n>
```

The response is an ordered change page with an opaque next cursor. The cursor covers
creates and subsequent updates so Fizzle can safely resume after interruption and
observe records that change while Weasel is still scanning. Fizzle polls from its
last committed cursor for the full engagement lifetime. Replaying a page is safe.

The export is built from Weasel's existing serializers (`body_serializer`,
`header_serializer`, `status_serializer`) and contains four logical record streams:

- **surface** — `SitemapEntry` + linked `Request`/`Response`: exact URL, method,
  parameter locations/shapes, status, content type, request/response linkage, body
  metadata, response headers, observation time, and stable source IDs.
- **session/auth** — `Cookie`, `Token`, `BrowserStorageItem`, and
  `AuthenticationAttempt`. Values are source-redacted; only safe metadata and presence
  flags cross the boundary.
- **scan config** — the authoritative host/path scope, allowed HTTP methods, throttle,
  auth mode, and depth. Fizzle uses this both for planning and mechanical enforcement.
- **findings** — existing `Vulnerability` + `Definition`, including stable IDs and
  request/response links, so agents enrich rather than re-discover or duplicate them.

Weasel owns redaction before export. Sensitive headers and configured body fields must
never cross the service boundary. Text bodies are included only up to a configured
size limit. For every body, the export records MIME type, original byte size, content
hash, and whether the body was omitted or truncated. Large or binary bodies remain in
Weasel and can be hydrated on demand by stable source ID.

REST is used for this feed because cursor pages are a better fit than per-record MCP
calls for a high-volume, continuously changing scan.

### Seam ② — Ingestion, reconciliation, and Planner events

A deterministic ingestion pipeline owns cursor polling, normalization,
reconciliation, and atomic cursor commits. Each Fizzle engagement owns a separate
SQLite database; source data from different engagements is never colocated.

The normalizer uses a two-level surface model:

1. A **canonical surface** groups a method, derived route pattern, and parameter shape
   (for example, `GET /users/{id}` with a path parameter).
2. **Source observations** retain every exact Edgescan, Weasel, or agent-generated
   request/response variant linked to that surface (for example, `/users/123` and
   `/users/456`). Status, body, role/session metadata when available, timestamps, and
   source identifiers are not collapsed.

This provides useful grouping without discarding value-specific evidence needed for
IDOR and business-logic analysis. Exact observations from multiple sources are linked
through explicit provenance relationships, not embedded provenance JSON.

Reconciliation performs conservative URL normalization (scheme/host casing, default
ports, fragments, path normalization, and stable parameter ordering), derives route
patterns separately, and preserves the exact observed URL. It never treats a derived
pattern as proof that two observations are interchangeable.

Within the per-engagement database, a source observation is upserted by
`(source, source_type, source_id)` and guarded by its source revision. A cursor is
committed only after its page and derived relationships are committed, making retries
and resumes idempotent.

Every committed import batch emits a Planner-triage event. The Planner may:

- enqueue tasks for newly discovered or materially changed in-scope surfaces;
- reprioritize or cancel queued tasks;
- leave already-running tasks undisturbed; and
- avoid duplicate work using stable task fingerprints tied to the canonical surface
  and playbook.

When imported evidence matches an existing Weasel finding, Fizzle links subsequent
reasoning and evidence to that finding and treats the work as enrichment.

### Seam ③ — Live hydration through the RAG MCP

Agents never call a Weasel data tool directly. When an agent requests content absent
from the engagement RAG — for example, an omitted response body — the **RAG MCP**
hydrates it from Weasel by stable source ID. The returned content remains subject to
Weasel's source-side redaction and body-size policy.

Every hydrated result is persisted as, or merged into, a source observation before it
is returned. Other agents can then reuse it, citations remain reproducible, and a
later report does not depend on mutable live state. Continuous cursor import is the
main freshness mechanism; live hydration is the full-fidelity escape hatch.

### Agent HTTP requests — policy and evidence

Agents may use `curl` to reproduce hypotheses and confirm findings. Before execution,
a Claude hook validates the request against the latest imported Weasel configuration:

- target host and path must be within the customer-authorized boundary;
- the HTTP method must be allowed; and
- the request must comply with Weasel's throttle.

Requests outside the boundary — including context-only Edgescan locations — are
blocked before transmission. In the current phase, Fizzle does not provide
authentication material for active requests.

Every allowed `curl` request and response is captured automatically as an
agent-generated source observation. Before persistence, the capture pipeline applies
the same redaction-policy contract and body-size policy as the Weasel export. Captured
evidence is linked to its canonical surface and can be cited directly by hypotheses,
reasoning, and findings.

### Seam ④ — Finding write-back (phase 2)

Agents write hypotheses and findings into the RAG with explicit citations to the
observations they reasoned over. A finding becomes confirmed when an agent successfully
reproduces it; the reproduction traffic is part of its evidence. The downstream human
approval interface is separate and is not designed here.

A deterministic `WriteBack::Job` syncs reproduced findings to Weasel. If the finding
matches an existing Weasel `Vulnerability`, the job links and enriches that record
instead of creating a duplicate. New findings use an idempotent external-finding ID.

**Required Weasel-side change:** Weasel's `Vulnerability` requires `definition` +
`scan_task` + request linkage via `scan_events`; a new LLM finding has none natively.
Weasel needs an external-findings intake that:

- accepts a finding with one or more cited `Request`/`Response` or captured-evidence
  identifiers;
- attaches new findings to an **AI-discovered `Definition` family** (for example,
  `ai_idor` or `ai_logic_flaw`, with check name, description, and remediation);
- links to and enriches an existing vulnerability when one is supplied; and
- creates a synthetic `ScanTask` (or supports a nullable-task finding path) so Weasel
  remains the reporting source of truth.

This seam is designed now and implemented after ingestion and agent reasoning work
end to end.

## 5. Engagement RAG model (SQLite + FTS5, via MCP)

Each engagement has one self-contained SQLite database. It contains the following
logical tables; exact column names remain an implementation detail.

| table | purpose |
|---|---|
| `engagement` | The `scan_id`, lifecycle state, schema version, configuration revision, and timestamps. One row per database. |
| `surface` | Canonical method + route pattern + parameter shape, scope status, and first/last seen times. |
| `observation` | Exact source occurrence linked to a surface: source/type/id/revision, observed URL and params, status, content metadata/text, timestamps, and safe request/response metadata. |
| `source_finding` | Imported Edgescan or Weasel finding with upstream identity, state, definition, and links to observations. |
| `rag_record` | Agent-created `hypothesis`, `reasoning`, `finding`, or `summary`, plus lifecycle and confirmation state. |
| `citation` | Explicit many-to-many links from RAG records to observations, source findings, and other RAG records. |
| `finding_link` | Links an agent finding to an existing Weasel vulnerability or an idempotent external-finding ID. |
| `ingestion_cursor` | Last committed cursor and poll metadata for resumable Weasel import; Edgescan seed completion state. |
| `task_fingerprint` | Planner deduplication and the queued/running/completed/cancelled task state associated with a surface/playbook. |

FTS5 indexes safe text from observations and RAG records. Structured columns support
exact filters such as `method = POST`, route pattern, source, status, content type,
scope state, and confirmation state. Large/binary bodies are represented by their
metadata and source pointer until hydrated.

The provenance backbone is explicit:

```text
canonical surface ← exact source observation ← citation ← reasoning/finding
                         ↑
       edgescan · weasel · agent_http
```

This relationship supports multi-source reconciliation, exact evidence chains,
finding enrichment, reproducible reports, and phase-2 write-back.

## 6. How the agent harness consumes it

The legwork harness carries over, with an event-driven planning loop:

- **Team Lead/Planner** performs an initial triage as soon as seed data is available
  and triages again after every committed Weasel import batch. It can enqueue,
  reprioritize, and cancel queued tasks as the scan evolves.
- **Recon Coordinator + sub-agents** search the RAG first so LLM budget goes to IDOR,
  business-logic reasoning, and deobfuscation rather than repeating the crawl.
- **Active reproduction** uses policy-checked `curl` when the evidence supports a
  hypothesis. Automatic capture makes the resulting request/response part of the RAG.
- **Playbooks** such as `idor_hunt` and `needs_recon` are task templates gated on the
  required ingested data and on current Weasel authorization.
- **Live hydration** is requested through the RAG MCP when a source observation is
  present but its body or other detail was omitted.
- **Historical gaps** inside current authorization are high-priority candidates;
  out-of-scope history is context-only.

## 7. Boundaries and isolation

- **Engagement lifecycle** — input is the explicit `scan_id`; output is one isolated
  engagement database. It owns startup, the one-time Edgescan seed, continuous Weasel
  polling, and shutdown. Weasel polling stops only when Fizzle closes the engagement.
- **Ingestion pipeline** — code, not agents. Owns seams ⓪–②, cursor transactions,
  normalization, reconciliation, and Planner events. It is independently testable
  with faked source pages.
- **RAG + MCP server** — the only agent-facing source-data interface. Consumers depend
  on MCP tool contracts rather than the SQLite schema. Live Weasel access is hidden
  behind and persisted by this boundary.
- **Outbound-request hook** — the enforcement boundary for agent HTTP. It reads the
  latest imported Weasel policy, blocks unauthorized requests, applies throttling,
  and captures/redacts allowed traffic.
- **WriteBack::Job** — code, not agents. Owns seam ④. Input is reproduced RAG
  findings; output is Weasel vulnerability enrichment or creation. Human approval is
  outside this component.
- **Weasel changes** are additive and isolated: one versioned cursor export (①), a
  source-redacted hydration contract (③), and an external-findings intake + AI
  `Definition` family (④). They do not alter Weasel's existing crawl or check flow.

## 8. Testing

- **Continuous ingestion** — faked cursor pages cover initial import, records added or
  updated mid-scan, replay, crash-before-cursor-commit, resume, polling after Weasel
  completion, and shutdown only on Fizzle close.
- **Isolation** — two engagement databases cannot query or cite one another's data.
- **Reconciliation** — fixtures cover Edgescan/Weasel overlap, exact variants linked
  to one derived route pattern, multiple roles/statuses/bodies, dynamic path IDs,
  in-scope gaps, and context-only out-of-scope history.
- **Body policy** — text caps, binary omission, hash/size metadata, truncation flags,
  source-side redaction, and persisted hydration are tested without network access.
- **Planner events** — a committed import batch can add, reprioritize, or cancel queued
  work without duplicating task fingerprints or disturbing running work.
- **RAG MCP** — `rag_search`, `rag_get`, `rag_write`, citation traversal, and hydration
  are tested through the tool contract.
- **Outbound HTTP hook** — host/path scope, allowed/disallowed methods, throttle,
  context-only targets, automatic capture, redaction, and body limits are tested with
  a fake executor; no real target traffic is sent.
- **Finding lifecycle** — reproduction evidence confirms a finding; matching Weasel
  findings are linked and enriched; new external IDs are idempotent.
- **Write-back** — a faked Weasel intake asserts the finding-to-`Vulnerability`
  mapping, AI `Definition`, evidence linkage, enrichment, and synthetic `ScanTask`.

## 9. Phasing

1. **Phase 1 — progressive data and reasoning (seams ⓪–③).** One-time Edgescan seed,
   continuous Weasel cursor import, two-level reconciliation, per-engagement RAG,
   event-driven Planner triage, persisted live hydration, policy-checked unauthenticated
   `curl`, and automatic evidence capture. Findings live in Fizzle's report.
2. **Phase 2 — write-back (seam ④).** Weasel external-findings intake, AI
   `Definition` family, finding enrichment/linking, and `WriteBack::Job`, making Weasel
   the reporting source of truth.
3. **Deferred — authenticated active testing.** Credential acquisition, secret
   injection, session selection, and role-aware active testing require a separate
   design before agents may use authenticated requests.

## 10. Open items for implementation planning

- Exact versioned Weasel export envelope, change-revision semantics, cursor expiry,
  page limits, and polling/backoff cadence.
- Exact field allowlist and shared redaction-policy contract for the Weasel export and
  agent HTTP capture.
- Text-body size limit and the source-redacted live hydration response shape.
- The Edgescan operationId(s) for asset sitemap/history and their mapping from
  `scan_id`.
- Conservative URL canonicalization and route-pattern derivation heuristics,
  especially UUIDs, numeric IDs, slugs, and nested parameter shapes.
- Whether the internal RAG-to-Weasel hydration contract is one generic fetch operation
  or several typed operations. This choice is hidden from agents.
- Exact evidence requirements for declaring an agent reproduction successful.
