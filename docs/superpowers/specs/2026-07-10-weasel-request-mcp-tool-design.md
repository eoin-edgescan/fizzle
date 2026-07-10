# `weasel_request` — Active-Request MCP Tool

**Date:** 2026-07-10
**Status:** Design approved, pending spec review
**Parent:** [`2026-07-10-weasel-edgescan-integration-design.md`](2026-07-10-weasel-edgescan-integration-design.md)
**Phasing:** This is the **phase-2 upgrade** to the parent's phase-1 active-testing path.
Phase 1 has agents send **hook-checked `curl`** (a Claude hook enforces scope/methods/
throttle client-side; active-test auth is deferred). This tool supersedes that path in
phase 2 — moving enforcement server-side and enabling authenticated active testing.

---

## 1. Goal

Let Fizzle's agents issue live HTTP requests **through Weasel** instead of client-side
`curl`, so every agent request inherits Weasel's full middleware stack — authentication,
cookie jar, anti-CSRF token handling, scope enforcement, throttle, request logging, and
OAST — and is persisted as a Weasel `Request`/`Response` the agent can cite in a finding.

It closes the two gaps the phase-1 hook-checked-curl path leaves open:

- **Enforcement moves server-side.** Phase 1's Claude hook checks scope/methods/throttle
  in Fizzle *before* sending; this tool enforces them inside Weasel via `host_validator`,
  where an autonomous agent cannot route around them.
- **Authenticated active testing becomes possible.** Phase 1 defers active-test auth;
  here the `authentication`/`cookie_jar`/`token` middleware supplies an authenticated
  session automatically — which is what makes authenticated IDOR testing (replay
  user-A's request for user-B's object) work.

## 2. Why through Weasel

`Weasel::Http::Client#send_request(request, configuration_override:)` already runs a
request through the middleware chain (`authentication`, `cookie_jar`,
`token_injector`/`token_extractor`, `custom_headers`, `user_agent`, `encoding`,
`content_length`) and the `RequestLifecycle`. A request is a plain hash consumed by
`Weasel::ScanConfiguration::RequestInterface` (`url`, `method`, `headers`,
`query_params`, `body_format`, `body_template`). That hash **is** the tool's wire format.

| Middleware / feature | What the agent gets for free |
|---|---|
| `authentication` + `cookie_jar` + `token_injector/extractor` | Authenticated session, cookies, anti-CSRF tokens — re-hydrated from the scan's stored auth config; agents never log in or manage tokens |
| `host_validator` (scope) | Out-of-scope requests are **rejected** — a hard safety boundary for an autonomous agent |
| throttle (`Http::Configuration`) | Same rate limits as the sanctioned scan |
| request logging → `Request`/`Response` | Every agent request persisted, tagged `created_via = "fizzle"` |
| OAST session | Blind/out-of-band findings correlate callbacks |

## 3. Where it lives — a new Weasel MCP server

**Correction to assumption:** Weasel's existing `mcp/` directory is the *Ruby Advisory
Database* (bundler-audit data), **not** a Model-Context-Protocol server. Weasel has no
MCP server today; one must be built.

Follow legwork's proven pattern (`app/services/mcp/rag_server.rb` + `rag_client.rb`,
executable `bin/legwork-rag-mcp`, `mcp` gem):

- **`app/services/mcp/weasel_mcp_server.rb`** — registers tools; `weasel_request` is the
  first. (The integration design's live-delta read and finding write-back tools land on
  the same server later.)
- **`bin/weasel-mcp`** — runs the server over HTTP transport (mirroring the Edgescan MCP
  at `http://localhost:9000/mcp`), bearer-token authenticated.
- Fizzle connects as an MCP client via its `mcpServers` config, exactly as it does for
  the RAG and `edge-cli`.

The tool must run **inside the Weasel process** — it needs the live `Http::Client`, the
scan's configuration, and the DB. A thin adapter; all real work is `Http::Client`.

## 4. Tool contract

```
weasel_request(
  scan_id:  <weaver_id | scan id, binds request to scan config + auth session>,
  request: {
    url:           string,           # required
    method:        "GET"|"POST"|...  # required
    headers:       [{name, value}],  # optional
    query_params:  [{name, value}],  # optional
    body_format:   "form"|"json"|"raw"|null,
    body_template: object|string     # optional
  },
  options: {                         # optional, bounded
    follow_redirects: bool,
    max_body_bytes:   int            # response body truncation for the LLM
  }
)
→ {
    status:       int,
    headers:      [{name, value}],   # response headers
    body:         string,            # truncated to max_body_bytes
    body_truncated: bool,
    timing_ms:    int,
    request_id:   int,               # persisted Weasel Request id  ← citation key
    response_id:  int,               # persisted Weasel Response id
    scope_ok:     true               # (errors below when false)
  }
```

The `request` object maps 1:1 onto `RequestInterface`. `request_id`/`response_id` are the
tool's most important output: they are the citation key a finding uses (RAG
`source = weasel`, `source_id = request_id`), which makes write-back (seam ④) almost free.

## 5. Execution path

1. **Resolve scan** → load the scan's `Http::Configuration` (throttle, throttleable
   hosts, proxy, cert, timeout) and its auth configuration. If the session is stale, the
   `authentication` middleware re-establishes it from the scan's stored auth config.
2. **Scope check** via `host_validator`. Out-of-scope → return a structured
   `scope_denied` error (agent-visible, not an exception): `{error: "out_of_scope",
   host: ...}`. The agent cannot reach hosts outside the scan's scope.
3. **Build** the request hash → `RequestInterface`.
4. **Send** via `Http::Client#send_request` with the scan's configuration, so the full
   middleware chain and `RequestLifecycle` run — identical to the scanner's own path.
5. **Persist** the `Request`/`Response` under the scan, tagged `created_via = "fizzle"`
   (new value alongside `"scanner"`, `"reflection_checker"`).
6. **Return** the response mapped to the contract, body truncated to `max_body_bytes`
   with `body_truncated`, plus the persisted record ids.

## 6. Guardrails

- **Scope:** enforced server-side via `host_validator`; never bypassable by the agent.
- **Secrets:** cookie/token *values* are handled by middleware and **never returned** to
  the LLM — the agent sees behavior, not credentials.
- **Throttle = backpressure:** parallel sub-agents share one rate budget; the tool call
  blocks/queues under throttle. The Fizzle harness must treat `weasel_request` as
  potentially slow and not assume immediate return.
- **Body size:** responses truncated to `max_body_bytes` for the LLM; the full body is
  retrievable via the live-delta read tool using `response_id`.
- **Provenance:** `created_via = "fizzle"` keeps AI traffic distinguishable from the
  sanctioned crawl so it never pollutes the crawl surface and stays auditable.
- **Per-engagement cap (optional):** a max-requests budget per engagement as a runaway
  guard, logged when hit (no silent cap).

## 7. Boundaries & isolation

- **`WeaselMcpServer` / `weasel_request` handler** — thin adapter. Input: the tool
  contract. Output: the response contract. Depends only on `Http::Client`,
  `RequestInterface`, `host_validator`, and the `Request`/`Response` persistence.
- **`Weasel::Http::Client`** — unchanged; reused as-is.
- **Only additive Weasel changes:** the new MCP server + `bin/weasel-mcp`, the `"fizzle"`
  `created_via` value, and (if not already surfaced) a helper to load a scan's
  `Http::Configuration` + auth session by id. None touch the existing scan flow.

## 8. Testing

- **Contract tests, faked `Http::Client`:** assert the `request` hash → `RequestInterface`
  mapping, response → contract mapping (incl. `request_id`/`response_id`), body truncation,
  and `created_via = "fizzle"` tagging.
- **Scope test:** an out-of-scope URL returns the structured `out_of_scope` error and
  sends nothing.
- **Auth/session integration test:** against a local authenticated target, assert the
  cookie jar / token middleware produced an authenticated request (mirrors Weasel's
  existing middleware specs and legwork's injected-client approach).
- **Throttle test:** concurrent calls respect the scan's throttle.

## 9. Relationship to the parent design

- **Phase 2 upgrade to active testing.** In phase 1, agents use hook-checked `curl`
  (client-side policy hook, auth deferred). This tool replaces that path in phase 2,
  hardening enforcement (server-side `host_validator`) and adding authenticated testing.
  Phase 1's evidence-capture contract is preserved: agent requests remain captured as
  Weasel records — now natively, tagged `created_via = "fizzle"`.
- **Upgrades seam ③** from read-only live hydration to read **+ active request** through
  Weasel. The read/hydration fetch-by-id tool is a sibling on the same MCP server.
- Directly enables the active-testing playbooks (the board's `idor_hunt`).
- Feeds **seam ④**: findings cite the `request_id` this tool persists, so write-back maps
  a finding to a real Weasel `Request` with no extra correlation work.
- Its arrival is the point at which the parent's "active-test authentication: deferred"
  decision is revisited.

## 10. Open items for implementation planning

- Confirm the helper/path that turns a `scan_id` into a live `Http::Configuration` +
  authenticated session (does one exist, or is it new glue?).
- Whether `weasel_request` and the read-delta tool share one MCP server process from the
  start (recommended) or are split.
- WebSocket / non-HTTP requests — out of scope for v1 (HTTP methods only).
- Exact `max_body_bytes` default and per-engagement request cap.
