# `weasel_request` MCP Tool Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let Fizzle's recon agent issue live HTTP requests *through Weasel* — inheriting Weasel's auth/cookie/anti-CSRF/throttle middleware and persisting a citable `Request`/`Response` — instead of the deferred client-side requester.

**Architecture:** Weasel exposes an MCP endpoint (`POST /mcp`, bearer-auth) hosting one tool, `weasel_request`. The tool resolves a scan by `weaver_id`, checks target scope against `scan.locations`, then runs Weasel's canonical three-step send path (`request_processor.process!` → `client.send_request` → `response_processor.process!`) — which applies the full middleware chain and persists both records — and returns a truncated response plus the persisted `request_id`/`response_id`. Fizzle reaches it with a thin HTTP JSON-RPC client (`Mcp::WeaselClient`) that mirrors the existing in-process `RagAgentClient`. The Fizzle harness binds `scan_id` and a body cap; the agent only supplies `{method, url, headers, body}`.

**Tech Stack:** Ruby, Rails (Weasel is a Rails app; Fizzle is Rails 8), RSpec, hand-rolled JSON-RPC (no new gem), `Net::HTTP` (stdlib) for the Fizzle→Weasel transport.

## Global Constraints

- **Two repos.** Part A lands in **Weasel** (`/Users/eoinoc/Development/weasel`) on branch **`spike/weasel_mcp`** — **additive only**, no change to the existing scan flow. Part B lands in **Fizzle** (`/Users/eoinoc/Development/fizzle`) straight to **`main`** (per standing user instruction).
- Every new Ruby file starts with `# frozen_string_literal: true`.
- **No new runtime gem.** The Weasel MCP server is a hand-rolled JSON-RPC dispatcher; the Fizzle client uses stdlib `Net/HTTP`. This avoids the `mcp` gem version split (Weasel 0.10.0 transitive vs Fizzle 0.23).
- **Wire-frame contract (both sides must match exactly):**
  - Request: `{"jsonrpc":"2.0","id":<int>,"method":"tools/call","params":{"name":"weasel_request","arguments":{...}}}`
  - Success reply: `{"jsonrpc":"2.0","id":<int>,"result":{"content":[{"type":"text","text":"<JSON string>"}]}}`
  - Protocol error reply: `{"jsonrpc":"2.0","id":<int>,"error":{"code":<int>,"message":"..."}}`
  - A **tool-level** error (out-of-scope, resolve failure) is a *successful* reply whose `text` payload is `{"error":"...", ...}` — so the agent sees it and can adapt, exactly as `ToolExecutor#call` already does for RAG tools.
- **`weasel_request` tool arguments (the tool's own contract, includes `scan_id`):**
  `scan_id` (string), `method` (string), `url` (string), `headers` (array of `{name,value}`, optional), `body` (string, optional), `max_body_bytes` (integer, optional, default 8192). Required: `scan_id`, `method`, `url`.
- **`weasel_request` result payload:**
  `{status:int, headers:[{name,value}], body:string, body_truncated:bool, timing_ms:int, request_id:int, response_id:int}` — or `{error:"out_of_scope", host:string}` / `{error:"unknown_scan", scan_id:string}`.
- **Provenance:** every tool-sent request is tagged `created_via: :fizzle`.
- **Secrets never cross the boundary:** cookie/token *values* are handled by Weasel middleware and are never placed in the returned payload — the agent sees behaviour, not credentials.

## Deviations from the spec (`docs/superpowers/specs/2026-07-10-weasel-request-mcp-tool-design.md`)

Recorded so the reviewer isn't surprised — each is a simplification justified by the code mapping:

1. **Transport:** Rails-mounted `POST /mcp` endpoint, not a standalone `bin/weasel-mcp` process. The tool needs the live Rails env anyway; mounting reuses the running app's DB pool and loaded models and is testable as a request spec.
2. **No `mcp` gem:** hand-rolled JSON-RPC dispatcher (see Global Constraints rationale).
3. **Flat arguments:** `{method,url,headers,body}` top-level instead of nested `request:{}`/`options:{}`. `query_params`, `body_format`, `body_template` are dropped for v1 — the agent puts params in the URL and sends a raw `body`. (Flagged as a v1 boundary; revisit if a playbook needs structured bodies.)
4. **Scope:** enforced by an explicit host match against `scan.locations`, because `host_validator` turned out to be an SSRF (private/loopback IP) guard, not a target-scope check. Host-level match for v1 (not path-prefix).
5. **`created_via`:** added as a model enum value only — the column already exists, so **no migration**.

---

# Part A — Weasel (`/Users/eoinoc/Development/weasel`, branch `spike/weasel_mcp`)

> Test note: Weasel's `test`-DB schema load is known-broken (pre-existing, unrelated). Tasks A1–A3 are therefore designed as **DB-free POROs tested with injected fakes**. Task A4 (controller + real scan) is verified as a request spec where the DB permits, otherwise via the boot-script fallback described in that task.

## Task 1: `created_via: :fizzle` enum value

**Files:**
- Modify: `app/models/request.rb:64-69` (the `enum :created_via` hash)
- Test: `spec/models/request_created_via_spec.rb` (Create)

**Interfaces:**
- Produces: `Request.created_vias` includes `"fizzle" => 4`; `request.fizzle!` / `request.created_via = :fizzle` valid.

- [ ] **Step 1: Write the failing test**

```ruby
# spec/models/request_created_via_spec.rb
# frozen_string_literal: true
require "rails_helper"

RSpec.describe Request, "created_via" do
  it "offers a :fizzle provenance value distinct from scanner" do
    expect(described_class.created_vias).to include("fizzle")
    expect(described_class.created_vias["fizzle"]).to eq(4)
  end
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bin/rspec spec/models/request_created_via_spec.rb` (or `bundle exec rspec ...`)
Expected: FAIL — `"fizzle"` not in `created_vias`.
If the whole suite can't boot the test DB, load the enum in isolation instead: `bin/rails runner 'p Request.created_vias'` and confirm `"fizzle"` is absent.

- [ ] **Step 3: Add the enum value**

In `app/models/request.rb`, extend the existing hash (keep the existing keys/values unchanged):

```ruby
enum :created_via, {
  :crawler => 0,
  :reflection_checker => 1,
  :authenticator => 2,
  :scanner => 3,
  :fizzle => 4
}
```

- [ ] **Step 4: Run it to verify it passes**

Run: `bin/rspec spec/models/request_created_via_spec.rb`
Expected: PASS. (Fallback: `bin/rails runner 'p Request.created_vias'` shows `"fizzle"=>4`.)

- [ ] **Step 5: Commit**

```bash
git add app/models/request.rb spec/models/request_created_via_spec.rb
git commit -m "feat(mcp): add :fizzle created_via provenance for agent requests"
```

## Task 2: `Weasel::Mcp::WeaselRequestTool` — scope check, send, contract mapping

The heart of the feature: a PORO adapter over the scan-bound send path. Scan resolution, the clock, and (in tests) the scan itself are injected so this is fully DB-free to test.

**Files:**
- Create: `lib/weasel/mcp/weasel_request_tool.rb`
- Test: `spec/weasel/mcp/weasel_request_tool_spec.rb`

**Interfaces:**
- Consumes: a `scan` object responding to `locations` (Array<String>), `requests` (responding to `build(attrs) → request`), `request_processor` (responding to `process!(request)`), `client` (responding to `send_request(request) → response`), `response_processor` (responding to `process!(response)`). A `request` responds to `id`. A `response` responds to `status_code`, `headers`, `body`, `id`, and `request=`. (These accessor names are confirmed in Step 0.)
- Produces:
  - `Weasel::Mcp::WeaselRequestTool.new(scan_resolver:, clock:)` — `scan_resolver` is `->(scan_id) { scan_or_nil }` (default `->(id) { Scan.find_by(:weaver_id => id) }`); `clock` defaults to a monotonic seconds lambda.
  - `#name → "weasel_request"`
  - `#tool_spec → {name:, description:, input_schema:}` (used by `tools/list`)
  - `#call(arguments) → Hash` where `arguments` is a string-keyed hash; returns the result payload.

- [ ] **Step 0: Confirm two Weasel model shapes, then adjust the code in Step 3 if they differ**

Read `app/models/response.rb` and `app/models/request.rb` and confirm:
- **Response accessors** for status / headers / body / id. The code below assumes `response.status_code`, `response.headers`, `response.body`, `response.id`. If Weasel names them differently (e.g. `status`, `code`), change the three references in `#present_response` and the fake in the spec together.
- **Request headers input format** accepted by `requests.build(:headers => ...)`. The code below passes an array of `{ "name" =>, "value" => }` hashes (matching `RequestInterface`/`NameValuePair` shape). If the model expects a plain `{name => value}` hash, adjust `#header_hash_for_build` and the assertion in the spec together.

This is the single place real model shape matters; everything else is contract-level.

- [ ] **Step 1: Write the failing test**

```ruby
# spec/weasel/mcp/weasel_request_tool_spec.rb
# frozen_string_literal: true
require "weasel/mcp/weasel_request_tool"

RSpec.describe Weasel::Mcp::WeaselRequestTool do
  # Minimal fakes standing in for the scan-bound send path.
  FakeRequest  = Struct.new(:id, :attrs)
  FakeResponse = Struct.new(:status_code, :headers, :body, :id) do
    attr_accessor :request
  end

  let(:built) { [] }
  let(:processed_requests)  { [] }
  let(:processed_responses) { [] }
  let(:response) { FakeResponse.new(200, { "Content-Type" => "text/html" }, "hello world", 77) }

  let(:scan) do
    requests = Object.new.tap do |r|
      collected = built
      # build is called with keyword args (url:, method:, created_via:, ...) — capture them as a hash.
      r.define_singleton_method(:build) { |**attrs| FakeRequest.new(55, attrs).tap { |req| collected << req } }
    end
    resp = response
    pr = processed_requests
    prs = processed_responses
    Object.new.tap do |s|
      s.define_singleton_method(:locations) { ["http://target.test/"] }
      s.define_singleton_method(:requests) { requests }
      s.define_singleton_method(:request_processor) { Object.new.tap { |x| x.define_singleton_method(:process!) { |req| pr << req } } }
      s.define_singleton_method(:client) { Object.new.tap { |x| x.define_singleton_method(:send_request) { |_req| resp } } }
      s.define_singleton_method(:response_processor) { Object.new.tap { |x| x.define_singleton_method(:process!) { |r| prs << r } } }
    end
  end

  let(:ticks) { [1.0, 1.5] }
  subject(:tool) do
    described_class.new(scan_resolver: ->(id) { id == "scan-1" ? scan : nil },
                        clock: -> { ticks.shift })
  end

  def call(overrides = {})
    tool.call({ "scan_id" => "scan-1", "method" => "GET", "url" => "http://target.test/users/1" }.merge(overrides))
  end

  it "runs the three-step send path and maps the response to the contract" do
    result = call

    expect(processed_requests.size).to eq(1)     # request middleware ran + persisted
    expect(processed_responses.size).to eq(1)    # response middleware ran + persisted
    expect(result).to include(status: 200, request_id: 55, response_id: 77, body_truncated: false)
    expect(result[:headers]).to include(hash_including(name: "Content-Type", value: "text/html"))
    expect(result[:timing_ms]).to eq(500)        # (1.5 - 1.0) * 1000
  end

  it "tags the built request created_via: :fizzle" do
    call
    expect(built.first.attrs[:created_via]).to eq(:fizzle)
  end

  it "truncates the body to max_body_bytes and flags it" do
    result = call("max_body_bytes" => 5)
    expect(result[:body]).to eq("hello")
    expect(result[:body_truncated]).to be(true)
  end

  it "refuses an out-of-scope host without sending" do
    result = call("url" => "http://evil.test/steal")
    expect(result).to eq(error: "out_of_scope", host: "evil.test")
    expect(processed_requests).to be_empty
  end

  it "returns unknown_scan when the scan cannot be resolved" do
    result = tool.call({ "scan_id" => "nope", "method" => "GET", "url" => "http://target.test/" })
    expect(result).to eq(error: "unknown_scan", scan_id: "nope")
  end
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bin/rspec spec/weasel/mcp/weasel_request_tool_spec.rb`
Expected: FAIL with `cannot load such file -- weasel/mcp/weasel_request_tool`.

- [ ] **Step 3: Implement the tool**

```ruby
# lib/weasel/mcp/weasel_request_tool.rb
# frozen_string_literal: true

require "uri"

module Weasel
  module Mcp
    # Sends one HTTP request through a scan's live Weasel middleware chain and
    # persists it, returning a citable result. Thin adapter over the canonical
    # scan-bound send path (mirrors Weasel::Scanner::Check#make_request):
    #   request_processor.process! -> client.send_request -> response_processor.process!
    # Scan resolution and the clock are injected so the mapping is tested DB-free.
    class WeaselRequestTool
      DEFAULT_MAX_BODY = 8_192

      def initialize(scan_resolver: ->(id) { ::Scan.find_by(:weaver_id => id) },
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @scan_resolver = scan_resolver
        @clock = clock
      end

      def name = "weasel_request"

      def tool_spec
        {
          name: name,
          description: "Send a live HTTP request through this scan's Weasel middleware " \
                       "(auth, cookies, anti-CSRF, throttle). Persists a citable Request/Response. " \
                       "Only in-scope hosts are permitted.",
          input_schema: {
            type: "object",
            properties: {
              scan_id: { type: "string" },
              method: { type: "string" },
              url: { type: "string" },
              headers: { type: "array", items: {
                type: "object", properties: { name: { type: "string" }, value: { type: "string" } }
              } },
              body: { type: "string" },
              max_body_bytes: { type: "integer" }
            },
            required: %w[scan_id method url]
          }
        }
      end

      def call(arguments)
        args = arguments.transform_keys(&:to_s)
        scan = @scan_resolver.call(args["scan_id"])
        return { error: "unknown_scan", scan_id: args["scan_id"] } if scan.nil?

        target = parse(args["url"])
        return { error: "out_of_scope", host: target&.hostname } unless in_scope?(scan, target)

        send_through(scan, args, target)
      end

      private

      def send_through(scan, args, _target)
        request = scan.requests.build(
          url: args["url"], method: args["method"],
          headers: header_hash_for_build(args["headers"]), body: args["body"],
          created_via: :fizzle, status: "initialized"
        )
        scan.request_processor.process!(request)

        started = @clock.call
        response = scan.client.send_request(request)
        elapsed_ms = ((@clock.call - started) * 1000).round
        response.request = request
        scan.response_processor.process!(response)

        present_response(response, request, elapsed_ms, max_body_bytes(args))
      end

      def present_response(response, request, elapsed_ms, max_bytes)
        body, truncated = truncate(response.body, max_bytes)
        {
          status: response.status_code,
          headers: header_pairs(response.headers),
          body: body,
          body_truncated: truncated,
          timing_ms: elapsed_ms,
          request_id: request.id,
          response_id: response.id
        }
      end

      def in_scope?(scan, target)
        return false if target&.hostname.nil?

        scan.locations.any? do |loc|
          parse(loc)&.hostname == target.hostname
        end
      end

      def parse(url)
        URI.parse(url.to_s)
      rescue URI::InvalidURIError
        URI.parse(URI::DEFAULT_PARSER.escape(url.to_s))
      rescue StandardError
        nil
      end

      # Convert incoming [{name,value}] pairs to the shape requests.build expects.
      # Confirmed against app/models/request.rb in Step 0.
      def header_hash_for_build(headers)
        Array(headers).map { |h| h.transform_keys(&:to_s) }
                      .map { |h| { "name" => h["name"], "value" => h["value"] } }
      end

      def header_pairs(headers)
        case headers
        when Hash then headers.map { |name, value| { name: name.to_s, value: value.to_s } }
        when Array then headers.map { |h| p = h.respond_to?(:transform_keys) ? h.transform_keys(&:to_s) : h
                                     { name: p["name"].to_s, value: p["value"].to_s } }
        else []
        end
      end

      def truncate(body, max_bytes)
        s = body.to_s
        return [s, false] if s.bytesize <= max_bytes

        [s.byteslice(0, max_bytes), true]
      end

      def max_body_bytes(args)
        value = args["max_body_bytes"]
        value.to_i.positive? ? value.to_i : DEFAULT_MAX_BODY
      end
    end
  end
end
```

- [ ] **Step 4: Run it to verify it passes**

Run: `bin/rspec spec/weasel/mcp/weasel_request_tool_spec.rb`
Expected: PASS (5 examples). If `present_response` referenced wrong Response accessors, Step 0 flagged it — fix the three references and the `FakeResponse` fields together.

- [ ] **Step 5: Commit**

```bash
git add lib/weasel/mcp/weasel_request_tool.rb spec/weasel/mcp/weasel_request_tool_spec.rb
git commit -m "feat(mcp): weasel_request tool — scope-gated send through scan middleware"
```

## Task 3: `Weasel::Mcp::Server` — JSON-RPC dispatcher

A minimal `tools/list` + `tools/call` router that wraps a tool result in the MCP text-content frame Fizzle's client parses.

**Files:**
- Create: `lib/weasel/mcp/server.rb`
- Test: `spec/weasel/mcp/server_spec.rb`

**Interfaces:**
- Consumes: an array of tools, each responding to `name`, `tool_spec`, `call(arguments_hash) → Hash` (Task 2 satisfies this).
- Produces: `Weasel::Mcp::Server.new(tools:)`, `#handle_json(String) → String`.

- [ ] **Step 1: Write the failing test**

```ruby
# spec/weasel/mcp/server_spec.rb
# frozen_string_literal: true
require "json"
require "weasel/mcp/server"

RSpec.describe Weasel::Mcp::Server do
  let(:echo) do
    Object.new.tap do |t|
      t.define_singleton_method(:name) { "weasel_request" }
      t.define_singleton_method(:tool_spec) { { name: "weasel_request", description: "d", input_schema: {} } }
      t.define_singleton_method(:call) { |args| { echoed: args["url"] } }
    end
  end
  subject(:server) { described_class.new(tools: [echo]) }

  def rpc(hash) = JSON.parse(server.handle_json(JSON.generate(hash)))

  it "lists tools" do
    out = rpc(jsonrpc: "2.0", id: 1, method: "tools/list", params: {})
    expect(out.dig("result", "tools", 0, "name")).to eq("weasel_request")
  end

  it "calls a tool and wraps the result as text content" do
    out = rpc(jsonrpc: "2.0", id: 2, method: "tools/call",
              params: { name: "weasel_request", arguments: { "url" => "http://t/" } })
    payload = JSON.parse(out.dig("result", "content", 0, "text"))
    expect(payload).to eq("echoed" => "http://t/")
    expect(out["id"]).to eq(2)
  end

  it "returns a JSON-RPC error for an unknown tool" do
    out = rpc(jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "nope", arguments: {} })
    expect(out.dig("error", "message")).to match(/unknown tool/)
  end

  it "returns a JSON-RPC error for malformed json without raising" do
    out = JSON.parse(server.handle_json("{not json"))
    expect(out).to have_key("error")
  end
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bin/rspec spec/weasel/mcp/server_spec.rb`
Expected: FAIL — `cannot load such file -- weasel/mcp/server`.

- [ ] **Step 3: Implement the server**

```ruby
# lib/weasel/mcp/server.rb
# frozen_string_literal: true

require "json"

module Weasel
  module Mcp
    # Minimal MCP JSON-RPC dispatcher: tools/list + tools/call over a single
    # #handle_json entrypoint. Emits the same frame Fizzle's RagAgentClient parses
    # (result.content[0].text = JSON payload), so the two sides stay symmetric.
    class Server
      def initialize(tools:)
        @tools = tools.each_with_object({}) { |t, h| h[t.name] = t }
      end

      def handle_json(raw)
        request = JSON.parse(raw)
        dispatch(request)
      rescue JSON::ParserError => e
        JSON.generate(error_frame(nil, -32_700, "parse error: #{e.message}"))
      rescue StandardError => e
        JSON.generate(error_frame(nil, -32_603, e.message))
      end

      private

      def dispatch(request)
        id = request["id"]
        case request["method"]
        when "tools/list"
          JSON.generate(result_frame(id, tools: @tools.values.map(&:tool_spec)))
        when "tools/call"
          call_tool(id, request["params"] || {})
        else
          JSON.generate(error_frame(id, -32_601, "unknown method: #{request['method']}"))
        end
      end

      def call_tool(id, params)
        tool = @tools[params["name"]]
        return JSON.generate(error_frame(id, -32_601, "unknown tool: #{params['name']}")) if tool.nil?

        payload = tool.call(params["arguments"] || {})
        JSON.generate(result_frame(id, content: [{ type: "text", text: JSON.generate(payload) }]))
      end

      def result_frame(id, result) = { jsonrpc: "2.0", id: id, result: result }
      def error_frame(id, code, message) = { jsonrpc: "2.0", id: id, error: { code: code, message: message } }
    end
  end
end
```

- [ ] **Step 4: Run it to verify it passes**

Run: `bin/rspec spec/weasel/mcp/server_spec.rb`
Expected: PASS (4 examples).

- [ ] **Step 5: Commit**

```bash
git add lib/weasel/mcp/server.rb spec/weasel/mcp/server_spec.rb
git commit -m "feat(mcp): minimal JSON-RPC server (tools/list + tools/call)"
```

## Task 4: `McpController` — bearer-auth HTTP endpoint

Exposes the server at `POST /mcp`. `ActionController::API` avoids CSRF/view machinery; bearer auth compares against `WEASEL_MCP_TOKEN`.

**Files:**
- Create: `app/controllers/mcp_controller.rb`
- Modify: `config/routes.rb` (add one route)
- Test: `spec/requests/mcp_spec.rb`

**Interfaces:**
- Produces: `POST /mcp` accepting a JSON-RPC body, returning the server's JSON string; `401` without a valid bearer token.

- [ ] **Step 1: Write the failing test**

```ruby
# spec/requests/mcp_spec.rb
# frozen_string_literal: true
require "rails_helper"

RSpec.describe "POST /mcp", type: :request do
  before { allow(ENV).to receive(:[]).and_call_original }
  let(:token) { "s3cret" }
  def auth = { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }

  around do |ex|
    prev = ENV["WEASEL_MCP_TOKEN"]
    ENV["WEASEL_MCP_TOKEN"] = token
    ex.run
    ENV["WEASEL_MCP_TOKEN"] = prev
  end

  it "rejects a request without a valid bearer token" do
    post "/mcp", params: JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/list", params: {}),
                 headers: { "Content-Type" => "application/json" }
    expect(response).to have_http_status(:unauthorized)
  end

  it "lists tools for an authenticated caller" do
    post "/mcp", params: JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/list", params: {}), headers: auth
    expect(response).to have_http_status(:ok)
    names = JSON.parse(response.body).dig("result", "tools").map { |t| t["name"] }
    expect(names).to include("weasel_request")
  end
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bin/rspec spec/requests/mcp_spec.rb`
Expected: FAIL — routing error (no `/mcp`).
DB-blocked fallback: if the request spec can't boot the app because of the broken test DB, verify instead with a live server — `WEASEL_MCP_TOKEN=s3cret bin/rails server` in one shell, then `curl -s -XPOST localhost:3000/mcp -H 'Authorization: Bearer s3cret' -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'` — expect the tool list; the same curl without the header returns 401.

- [ ] **Step 3: Add the route**

In `config/routes.rb`, inside the `Rails.application.routes.draw do` block:

```ruby
post "/mcp", to: "mcp#handle"
```

- [ ] **Step 4: Implement the controller**

```ruby
# app/controllers/mcp_controller.rb
# frozen_string_literal: true

require "weasel/mcp/server"
require "weasel/mcp/weasel_request_tool"

# Bearer-authenticated MCP endpoint. Hosts the weasel_request tool so an external
# agent (Fizzle) can send scope-checked requests through this app's live middleware.
class McpController < ActionController::API
  before_action :authenticate_bearer!

  def handle
    json = server.handle_json(request.raw_post)
    render body: json, content_type: "application/json"
  end

  private

  def server
    Weasel::Mcp::Server.new(tools: [Weasel::Mcp::WeaselRequestTool.new])
  end

  def authenticate_bearer!
    expected = ENV["WEASEL_MCP_TOKEN"].to_s
    provided = request.headers["Authorization"].to_s.sub(/\ABearer /, "")
    return if expected.present? && ActiveSupport::SecurityUtils.secure_compare(provided, expected)

    head :unauthorized
  end
end
```

- [ ] **Step 5: Run it to verify it passes**

Run: `bin/rspec spec/requests/mcp_spec.rb`
Expected: PASS (2 examples). (Or the curl fallback from Step 2.)

- [ ] **Step 6: Commit**

```bash
git add app/controllers/mcp_controller.rb config/routes.rb spec/requests/mcp_spec.rb
git commit -m "feat(mcp): bearer-auth POST /mcp endpoint hosting weasel_request"
```

---

# Part B — Fizzle (`/Users/eoinoc/Development/fizzle`, branch `main`)

## Task 5: `Mcp::WeaselClient` — HTTP JSON-RPC client

Mirrors `lib/mcp/rag_agent_client.rb` but over HTTP, with the transport injected so tests never hit the network.

**Files:**
- Create: `lib/mcp/weasel_client.rb`
- Test: `spec/mcp/weasel_client_spec.rb`

**Interfaces:**
- Produces: `Mcp::WeaselClient.new(base_url:, token:, http: nil)` where `http` is an optional callable `->(json_string) { raw_response_string }` (default posts via `Net::HTTP`).
- `#request(scan_id:, method:, url:, headers: [], body: nil, max_body_bytes: 8192) → Hash` (the parsed tool payload). Raises on a JSON-RPC protocol `error`; a tool-level `{error:...}` payload is returned as-is.

- [ ] **Step 1: Write the failing test**

```ruby
# spec/mcp/weasel_client_spec.rb
# frozen_string_literal: true
require "json"
require "mcp/weasel_client"

RSpec.describe Mcp::WeaselClient do
  let(:sent) { [] }
  # Fake transport: capture the outbound frame, reply with a wrapped payload.
  let(:http) do
    ->(json) do
      sent << JSON.parse(json)
      JSON.generate(jsonrpc: "2.0", id: 1,
                    result: { content: [{ type: "text", text: JSON.generate(status: 200, request_id: 9) }] })
    end
  end
  subject(:client) { described_class.new(base_url: "http://weasel.test/mcp", token: "t", http: http) }

  it "sends a tools/call frame binding scan_id and returns the parsed payload" do
    result = client.request(scan_id: "scan-1", method: "GET", url: "http://target/users/1")

    expect(result).to eq("status" => 200, "request_id" => 9)
    frame = sent.first
    expect(frame["method"]).to eq("tools/call")
    expect(frame.dig("params", "name")).to eq("weasel_request")
    expect(frame.dig("params", "arguments")).to include("scan_id" => "scan-1", "url" => "http://target/users/1")
  end

  it "raises when the server returns a JSON-RPC protocol error" do
    erroring = ->(_json) { JSON.generate(jsonrpc: "2.0", id: 1, error: { code: -32_601, message: "unknown tool" }) }
    client = described_class.new(base_url: "http://weasel.test/mcp", token: "t", http: erroring)

    expect { client.request(scan_id: "s", method: "GET", url: "http://t/") }
      .to raise_error(/Weasel MCP error/)
  end
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bundle exec rspec spec/mcp/weasel_client_spec.rb`
Expected: FAIL — `cannot load such file -- mcp/weasel_client`.

- [ ] **Step 3: Implement the client**

```ruby
# lib/mcp/weasel_client.rb
# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module Mcp
  # Fizzle's path to the Weasel MCP endpoint. Mirrors RagAgentClient's JSON-RPC
  # shape, but over HTTP with a bearer token. The transport is injected (`http`)
  # so the harness is tested without the network. Serialised with a mutex so
  # concurrent sub-agent threads never interleave a frame.
  class WeaselClient
    def initialize(base_url:, token:, http: nil)
      @uri = URI.parse(base_url)
      @token = token
      @http = http || method(:post_over_net_http)
      @mutex = Mutex.new
      @id = 0
    end

    def request(scan_id:, method:, url:, headers: [], body: nil, max_body_bytes: 8_192)
      call("weasel_request",
           { scan_id: scan_id, method: method, url: url,
             headers: headers, body: body, max_body_bytes: max_body_bytes }.compact)
    end

    private

    def call(name, arguments)
      @mutex.synchronize do
        @id += 1
        frame = { jsonrpc: "2.0", id: @id, method: "tools/call",
                  params: { name: name, arguments: arguments } }
        response = JSON.parse(@http.call(JSON.generate(frame)))
        raise "Weasel MCP error calling #{name}: #{response['error']}" if response["error"]

        JSON.parse(response.dig("result", "content", 0, "text"))
      end
    end

    def post_over_net_http(json)
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl = (@uri.scheme == "https")
      post = Net::HTTP::Post.new(@uri.request_uri,
                                 "Content-Type" => "application/json",
                                 "Authorization" => "Bearer #{@token}")
      post.body = json
      http.request(post).body
    end
  end
end
```

- [ ] **Step 4: Run it to verify it passes**

Run: `bundle exec rspec spec/mcp/weasel_client_spec.rb`
Expected: PASS (2 examples).

- [ ] **Step 5: Commit**

```bash
git add lib/mcp/weasel_client.rb spec/mcp/weasel_client_spec.rb
git commit -m "feat(mcp): Mcp::WeaselClient — HTTP JSON-RPC client for weasel_request"
```

## Task 6: `ToolExecutor` — offer `weasel_request`, drop the placeholder path

Swap the disabled `http_request`/`requester` path for `weasel_request` routed through the injected Weasel client (Task 5). The executor binds `scan_id` (agent never supplies it). Its existing `rescue` (returning `"error: ..."`) already makes a failed call recoverable.

**Files:**
- Modify: `app/services/agents/tool_executor.rb`
- Test: `spec/services/agents/tool_executor_spec.rb`

**Interfaces:**
- Consumes: `Mcp::WeaselClient` (Task 5) as `weasel:`; a `scan_id` string.
- Produces: `ToolExecutor.new(rag:, producer:, events:, weasel: nil, scan_id: nil)`; dispatches `weasel_request`; `tool_specs(active_testing:)` includes the `weasel_request` spec (agent-facing: no `scan_id`) when active.

- [ ] **Step 1: Update the tests (replace the http_request cases)**

Replace the `http_request` example (lines ~36-41) with `weasel_request` coverage, and update the constructor in the `let(:executor)` to inject a fake weasel client. Add to `spec/services/agents/tool_executor_spec.rb`:

```ruby
  # Fake weasel client: records calls, returns a canned payload.
  let(:weasel_calls) { [] }
  let(:weasel) do
    calls = weasel_calls
    Object.new.tap do |w|
      w.define_singleton_method(:request) do |scan_id:, method:, url:, headers: [], body: nil, max_body_bytes: 8192|
        calls << { scan_id: scan_id, method: method, url: url }
        { "status" => 200, "request_id" => 9, "response_id" => 10 }
      end
    end
  end

  it "sends weasel_request through the client, binding the engagement scan_id" do
    executor = described_class.new(rag: rag, producer: "recon", scan_id: "scan-77", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })
    out = executor.call(name: "weasel_request", input: { "method" => "GET", "url" => "http://t/users/1" }, id: "1")

    expect(JSON.parse(out)).to include("request_id" => 9)
    expect(weasel_calls.first).to include(scan_id: "scan-77", url: "http://t/users/1")
    expect(events).to include(["mcp_call", "weasel_request"])
  end

  it "reports blocked when weasel_request has no client (active testing disabled)" do
    out = executor.call(name: "weasel_request", input: { "method" => "GET", "url" => "http://t/" }, id: "3")
    expect(JSON.parse(out)).to include("blocked" => true)
  end

  it "advertises weasel_request in the tool schema only when active testing is on" do
    on = described_class.tool_specs(active_testing: true).map { |t| t[:name] }
    off = described_class.tool_specs(active_testing: false).map { |t| t[:name] }
    expect(on).to include("weasel_request")
    expect(off).not_to include("weasel_request")
  end
```

Delete the old `"reports blocked when http_request has no requester"` example and any `http_request` references.

- [ ] **Step 2: Run it to verify it fails**

Run: `bundle exec rspec spec/services/agents/tool_executor_spec.rb`
Expected: FAIL — `weasel_request` unknown / constructor doesn't accept `weasel:`/`scan_id:`.

- [ ] **Step 3: Modify `ToolExecutor`**

- Change the constructor and instance vars:

```ruby
    def initialize(rag:, producer:, events:, weasel: nil, scan_id: nil)
      @rag = rag
      @producer = producer
      @events = events
      @weasel = weasel
      @scan_id = scan_id
    end
```

- In `dispatch`, replace the `http_request` branch:

```ruby
      when "weasel_request" then weasel_request(input)
```

- Replace the `http_request` tool in `tool_specs` (the `if active_testing` block):

```ruby
      if active_testing
        specs << tool("weasel_request",
                      "Send a live HTTP request through Weasel (auth, cookies, anti-CSRF, throttle). " \
                      "Persists a citable Request/Response; only in-scope hosts are allowed.",
                      { method: { type: "string" }, url: { type: "string" },
                        headers: { type: "array", items: {
                          type: "object", properties: { name: { type: "string" }, value: { type: "string" } }
                        } },
                        body: { type: "string" } },
                      %w[method url])
      end
```

- Replace the private `http_request` method with:

```ruby
    def weasel_request(input)
      unless @weasel
        emit("weasel_request", "weasel_request blocked (active testing disabled)")
        return JSON.generate(blocked: true, reason: "active_testing_disabled")
      end
      result = @weasel.request(scan_id: @scan_id, method: input["method"], url: input["url"],
                               headers: input["headers"] || [], body: input["body"])
      emit("weasel_request", "#{input['method']} #{input['url']} -> #{result['status'] || result['error']}")
      JSON.generate(result)
    end
```

- Update `emit` so a Weasel MCP call is classified as `mcp_call`:

```ruby
    def emit(name, detail)
      kind = name.start_with?("rag_") || name == "weasel_request" ? "mcp_call" : "hook_fire"
      @events.call(kind: kind, name: name, detail: detail)
    end
```

- [ ] **Step 4: Run it to verify it passes**

Run: `bundle exec rspec spec/services/agents/tool_executor_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/services/agents/tool_executor.rb spec/services/agents/tool_executor_spec.rb
git commit -m "feat(agents): route weasel_request through the Weasel MCP client"
```

## Task 7: Wire the Weasel client into the conductor, launcher, and recon prompt

Build the client from ENV in `Launcher`, inject through the conductor `Runner`, enable recon active testing when it's present, and pass `scan_id` to the executor. Nudge the recon prompt to use the new tool.

**Files:**
- Modify: `app/services/engagements/runner.rb`
- Modify: `app/services/engagements/launcher.rb`
- Modify: `app/services/agents/templates.rb`
- Test: `spec/services/engagements/runner_spec.rb`

**Interfaces:**
- Consumes: `Mcp::WeaselClient` (Task 5), `ToolExecutor.new(..., weasel:, scan_id:)` (Task 6).
- Produces: `Engagements::Runner.new(..., weasel: nil)` replaces `requester:`; recon runs active when `weasel` present.

- [ ] **Step 1: Update the conductor test**

In `spec/services/engagements/runner_spec.rb`, find where the runner is constructed and where active testing / recon tool specs are asserted (the current tests reference `requester:`). Update to inject a fake `weasel:` and assert recon is offered `weasel_request`. Minimal new expectation:

```ruby
  it "runs recon with active testing and binds scan_id when a weasel client is present" do
    weasel = instance_double("Mcp::WeaselClient")
    captured = nil
    allow(Agents::ToolExecutor).to receive(:new).and_wrap_original do |orig, **kwargs|
      captured = kwargs if kwargs[:producer] == "recon"
      orig.call(**kwargs)
    end

    described_class.new(engagement: engagement, llm: llm, store: store, seeder: seeder,
                        importer: importer, scope_policy: scope, weasel: weasel).call

    expect(captured[:weasel]).to eq(weasel)
    expect(captured[:scan_id]).to eq(engagement.scan_id)
  end
```

(Adjust `llm`/`seeder`/`importer`/`store`/`scope` to the doubles the existing spec already sets up. If existing examples pass `requester:`, change them to `weasel:` or drop that kwarg.)

- [ ] **Step 2: Run it to verify it fails**

Run: `bundle exec rspec spec/services/engagements/runner_spec.rb`
Expected: FAIL — `Runner` doesn't accept `weasel:`, or `ToolExecutor.new` isn't called with `weasel:`/`scan_id:`.

- [ ] **Step 3: Modify the conductor `Runner`**

- Constructor: replace `requester:` with `weasel:`:

```ruby
    def initialize(engagement:, llm:, store:, seeder:, importer:, scope_policy:, weasel: nil)
      @engagement = engagement
      @llm = llm
      @store = store
      @seeder = seeder
      @importer = importer
      @scope = scope_policy
      @weasel = weasel
      @rag = Mcp::RagAgentClient.new(Mcp::RagServer.build(@store))
    end
```

- In `call`, enable recon active testing from the client:

```ruby
      run_agent("recon", :recon, active_testing: !@weasel.nil?)
```

- In `run_agent`, pass the client and scan_id to the executor:

```ruby
      executor = Agents::ToolExecutor.new(rag: @rag, producer: role, events: event_sink(run),
                                          weasel: active_testing ? @weasel : nil,
                                          scan_id: @engagement.scan_id)
```

- [ ] **Step 4: Build the client in `Launcher#default_runner`**

Replace the deferred-requester comment block with real wiring. Add `require "mcp/weasel_client"` at the top of the file, and in `default_runner`:

```ruby
      base_url = ENV.fetch("WEASEL_BASE_URL")
      weasel = weasel_mcp_client
      Runner.new(
        engagement: engagement, llm: Llm::Client.new, store: store, scope_policy: scope,
        weasel: weasel,
        seeder: Ingestion::EdgescanSeeder.new(store: store, client: edgescan_client, scope_policy: scope),
        importer: Ingestion::WeaselImporter.new(
          store: store, scope_policy: scope,
          pages: Weasel::ExportPages.new(base_url: base_url, scan_id: engagement.scan_id)
        )
      )
    end

    # The Weasel MCP client for active testing. Nil (active testing off) unless both
    # env vars are set, so an unconfigured environment degrades to snapshot-only recon.
    def self.weasel_mcp_client
      url = ENV["WEASEL_MCP_URL"]
      token = ENV["WEASEL_MCP_TOKEN"]
      return nil if url.to_s.empty? || token.to_s.empty?

      Mcp::WeaselClient.new(base_url: url, token: token)
```

(Close the method with `end`. Remove the old `requester:`-omitted comment.)

- [ ] **Step 5: Nudge the recon prompt**

In `app/services/agents/templates.rb`, extend the `recon` user prompt so the agent knows the tool exists (only offered when active testing is on; harmless text otherwise):

```ruby
        user: <<~PROMPT
          Target: {{target}}
          Objective: {{objective}}

          Investigate the mapped surface for this engagement. Cite the observations you reason over.
          When active testing is available, confirm a hypothesis by sending a real request with
          weasel_request (it replays through the authenticated session) and cite the returned
          request_id. When you identify a likely issue, record it with rag_write (kind: "finding").
        PROMPT
```

- [ ] **Step 6: Run the conductor + template tests**

Run: `bundle exec rspec spec/services/engagements/runner_spec.rb spec/services/agents/templates_spec.rb`
Expected: PASS. (If no `templates_spec.rb` exists, skip it.)

- [ ] **Step 7: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS, 0 failures. Fix any example still referencing `requester:`.

- [ ] **Step 8: Commit**

```bash
git add app/services/engagements/runner.rb app/services/engagements/launcher.rb app/services/agents/templates.rb spec/services/engagements/runner_spec.rb
git commit -m "feat(engagements): wire Weasel MCP client for active recon testing"
```

---

# End-to-end verification (manual, after both parts merge)

Not a code task — the acceptance check once Part A is running and Part B is on main.

- [ ] Start Weasel with the endpoint live: `WEASEL_MCP_TOKEN=<t> bin/rails server` (in the Weasel repo).
- [ ] Point Fizzle at it: `export WEASEL_MCP_URL=http://localhost:3000/mcp WEASEL_MCP_TOKEN=<t>` (plus the existing `WEASEL_BASE_URL`).
- [ ] Smoke the endpoint directly:
  `curl -s -XPOST $WEASEL_MCP_URL -H "Authorization: Bearer $WEASEL_MCP_TOKEN" -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"weasel_request","arguments":{"scan_id":"<weaver_id>","method":"GET","url":"<in-scope url>"}}}'`
  Expect a payload with `request_id`/`response_id`; an out-of-scope `url` returns `{"error":"out_of_scope",...}` and persists nothing.
- [ ] Run an engagement with active testing: `bin/rails "fizzle:run[<scan>,<target>,confirm IDOR with a live request]"`. In the timeline UI, confirm a `weasel_request` event under recon and a finding that cites a `request_id`.
- [ ] Confirm provenance in Weasel: the new `Request` rows carry `created_via = "fizzle"` and are absent from the crawl surface.
```
