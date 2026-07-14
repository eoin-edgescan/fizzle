# Searchable Response Content + Agent Budget

**Date:** 2026-07-14
**Status:** Design approved, pending spec review
**Goal:** Make Fizzle's agents able to actually find vulnerabilities by (1) giving them
searchable response *content*, not just surface metadata, and (2) enough turn/token
budget to reason over it and write findings.

---

## 1. Motivation

Engagement 8 ingested 1,290 surface records but wrote **zero findings** and an empty
report. Root causes, from investigation:

- **Blind to content.** Ingested observations carry URL/method/status/content-type but
  `text` is effectively empty — response bodies live in Weasel's S3 and the export omits
  them. Every LLM-strength finding (IDOR clues, exposed secrets, deobfuscation, forms/params)
  requires *reading the response*.
- **Starved of budget.** `Agents::Runner` `max_turns: 8` and `Llm::Client`
  `max_tokens: 4096` truncate each agent mid-exploration, so recon never calls `rag_write`
  and finalise emits nothing.

Active testing (probing to confirm IDOR) is a separate, later concern (deferred). This
change targets **evidenced static findings** from readable content.

## 2. Key decisions

| Decision | Choice |
|---|---|
| Where response content enters | **Inline in the Weasel export**, as the record's searchable `text` — not an on-demand hydrator. Discovery needs FTS-searchable content; a hydrator only fetches what the agent already chose to read. |
| Weasel change location | `ScanExport::SurfacePresenter` on the `spike/weasel_mcp` branch (weasel repo). Additive, read-only. |
| Fizzle change for content | **None** — ingestion already stores and FTS-indexes `text`. |
| Body source | `Response#body` (lazy S3 load from `weasel_resources_bucket`). |
| Redaction/caps | Reuse existing `Weasel::Export::Redactor`: textual bodies only, capped (64 KB), binary omitted with metadata. |
| Agent turns | `Agents::Runner` default `max_turns` 8 → 30. |
| Agent tokens | `Llm::Client` `max_tokens` 4096 → 16 000 (confirm exact value against the claude-api reference at implementation). |
| Truncation handling | Log when a model turn stops with `stop_reason == "max_tokens"` (review finding #3). |

## 3. Component changes

### 3.1 Weasel — response body as searchable text (`ScanExport::SurfacePresenter`)

The surface record's `text` becomes the **redacted, capped response body**, and `body`
becomes the **response** body's metadata:

```json
{ "type": "surface", "source": "weasel", "source_type": "Request", "source_id": "8074",
  "method": "GET", "url": "http://evwa/…",
  "status": 200, "content_type": "text/html; charset=UTF-8",
  "text": "<!doctype html>…(capped response HTML)…",
  "body": { "mime": "text/html; charset=UTF-8", "bytes": 5120, "sha256": "…", "omitted": false } }
```

- Load via `@request.response&.body` (a `Weasel::Http::Body`; `.to_s` for the string).
- `@redactor.body(response_body_string, mime: response_content_type)` returns
  `{ text:, meta: }`; `text` is present only when the mime is textual and within the cap,
  otherwise `nil` with `omitted: true` metadata (unchanged Redactor behavior).
- The request body (empty for the GETs that dominate a crawl; POST params already live in
  `param_shape`/`url`) is no longer used for `text`. Deliberate simplification.
- `status`/`content_type` continue to come from the response.

**Cost:** one S3 body-load per exported record. Bounded by the cursor page `limit` and the
textual/size caps. Acceptable for typical crawl sizes; the export stays read-only and does
not alter Weasel's scan flow.

### 3.2 Fizzle — agent budget

- `Agents::Runner`: `max_turns` default 8 → 30. The conductor keeps calling
  `Agents::Runner.new(llm:, tool_executor:)` (default applies to all roles).
- `Llm::Client`: `max_tokens` 4096 → 16 000 (exact value confirmed against claude-api).
- `Agents::Runner`/`Llm`: when a response's `stop_reason == "max_tokens"`, log it (via
  `Rails.logger` in the client) so truncation is visible rather than silent.

No change to the RAG store, MCP server, ingestion normalizer, conductor flow, or UI —
searchable content flows through the existing `text` column and FTS index unchanged.

## 4. Error handling

- A `Response` with no body, a binary body, or an S3 miss → `text: nil` with body metadata
  (`omitted: true`); the record still exports (never raises). Existing Redactor + the
  ingestion per-record skip already cover this.
- Raised turn/token limits do not change failure semantics; a `max_tokens` truncation is
  logged, not fatal.

## 5. Testing

- **Weasel** `ScanExport::SurfacePresenter` spec: a crawled `Request` with a textual
  `Response` body exports `text` = the (capped) body and `body.omitted == false`; a binary
  or oversized response body exports `text: nil`, `omitted: true`, with mime/bytes/sha256.
- **Weasel** request spec: `GET /scans/:id/export` returns response-body text for a crawled
  request that has a response body.
- **Fizzle** `Agents::Runner` spec: honors an injected higher `max_turns` (runs more than 8
  tool rounds before stopping).
- **Fizzle** `Llm::Client` spec: sends the configured `max_tokens`; logs on
  `stop_reason == "max_tokens"`.
- End-to-end "search finds response content" is already covered by the ingestion FTS specs
  (a surface record's `text` is searchable) — no new Fizzle ingestion test needed.

## 6. Expected outcome & honest limits

With searchable content + budget, on a target like evwa the recon agent can search and read
response bodies and produce **evidenced static findings** — e.g. exposed backdoors that
return shells, disclosed private keys, secrets/tokens in responses, suspicious parameters —
citing the observation it read.

It still does **not** actively test: confirming IDOR/access-control by replaying requests as
a different user requires the outbound requester (deferred item #3). So expect strong,
cited static findings and hypotheses — not probe-confirmed exploitation.

## 7. Out of scope

- Active testing / `Http::Requester` wiring (deferred item #3).
- On-demand hydration endpoint + real `rag_hydrate` (the fake stays; revisit only if large/
  binary body access is needed later).
- Edgescan seed (still a no-op stub).
- Streaming responses.
