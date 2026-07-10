# Phase 1 — RAG MCP Server Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Put the engagement RAG store behind an MCP server — the single, only agent-facing interface to source data (spec §3, §6) — with `rag_search`, `rag_get`, `rag_write`, and the live-hydration tool `rag_hydrate` (seam ③).

**Architecture:** Mirror legwork's proven MCP pattern exactly: `Mcp::RagServer.build(store, hydrator:)` closes over one engagement's `Rag::EngagementStore` and defines the tools; an in-process `Mcp::RagAgentClient` issues JSON-RPC `tools/call` over `server.handle_json`, mutex-serialized so concurrent sub-agent threads never interleave a frame; a standalone `bin/fizzle-rag-mcp` runs the same server over stdio for inspection. Live hydration is an injected `hydrator` port so this plan stays self-contained and testable without Weasel.

**Tech Stack:** Ruby, the `mcp` gem (`~> 0.23`, as in legwork), the `Rag::EngagementStore` from Plan 1, RSpec.

## Global Constraints

- The RAG MCP is the **only** agent-facing interface to source data; agents never call a Weasel data tool directly (spec §3, §6, §7).
- One server instance fronts **one engagement's** store (the store is already per-engagement isolated); no `engagement_id` tool parameter.
- Every hydrated result is **persisted as/merged into an observation before it is returned**, so other agents reuse it and citations stay reproducible (spec seam ③).
- Live Weasel access is hidden behind and persisted by this boundary; the hydrator is an injected port, not a direct agent tool.
- Tool responses are `MCP::Tool::Response.new([{ type: "text", text: JSON.generate(...) }])` (legwork pattern).
- DRY, YAGNI, TDD, frequent commits.

---

### Task 1: MCP gem + server with store-backed tools

Adds the `mcp` gem and builds the server exposing `rag_search`, `rag_get`, `rag_write` over the store. Tested at the JSON-RPC contract level via `server.handle_json`.

**Files:**
- Modify: `Gemfile`
- Create: `lib/mcp/rag_server.rb`
- Test: `spec/mcp/rag_server_spec.rb`

**Interfaces:**
- Consumes: `Rag::EngagementStore` (`#search`, `#get_observation`, `#get_record`, `#write_record`).
- Produces:
  - `Mcp::RagServer.build(store, hydrator: nil, name: "fizzle-rag", version: "0.1.0")` → `MCP::Server`.
  - Tools: `rag_search{query, kind?, source?, method?}` → JSON array; `rag_get{entity, id}` → JSON object or `null` (`entity` ∈ `observation`/`record`); `rag_write{kind, producer, body, cites_observations?, cites_records?}` → JSON `{id}`.

- [ ] **Step 1: Add the mcp gem**

In `Gemfile`, add below the `sqlite3` line:

```ruby
gem "mcp", "~> 0.23"
```

Run: `bundle install`
Expected: `mcp` resolves and installs.

- [ ] **Step 2: Write the failing test**

`spec/mcp/rag_server_spec.rb`:

```ruby
# frozen_string_literal: true

require "json"
require "rag/engagement_store"
require "mcp/rag_server"

RSpec.describe Mcp::RagServer do
  subject(:server) { described_class.build(store) }

  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  def call_tool(name, arguments)
    request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                params: { name: name, arguments: arguments } }
    response = JSON.parse(server.handle_json(JSON.generate(request)))
    raise "tool error: #{response['error']}" if response["error"]

    JSON.parse(response.dig("result", "content", 0, "text"))
  end

  it "writes a record and returns its id" do
    result = call_tool("rag_write", { kind: "hypothesis", producer: "agent", body: "possible IDOR" })

    expect(result["id"]).to be_a(Integer)
  end

  it "searches records written through the tool" do
    call_tool("rag_write", { kind: "hypothesis", producer: "agent", body: "possible IDOR on orders" })

    results = call_tool("rag_search", { query: "IDOR" })

    expect(results.map { |r| r["entity"] }).to include("record")
  end

  it "gets a record by entity and id" do
    id = call_tool("rag_write", { kind: "finding", producer: "agent", body: "confirmed" })["id"]

    result = call_tool("rag_get", { entity: "record", id: id })

    expect(result).to include("kind" => "finding", "body" => "confirmed")
  end
end
```

- [ ] **Step 3: Run the test to verify it fails**

Run: `bundle exec rspec spec/mcp/rag_server_spec.rb`
Expected: FAIL — `cannot load such file -- mcp/rag_server`.

- [ ] **Step 4: Write the server**

`lib/mcp/rag_server.rb`:

```ruby
# frozen_string_literal: true

require "mcp"
require "json"

module Mcp
  # The only agent-facing interface to engagement source data (spec §3, §6). The
  # store is closed over, so the same builder serves an in-process transport (the
  # harness path, via RagAgentClient) or a standalone stdio server
  # (bin/fizzle-rag-mcp). `hydrator` backs rag_hydrate (seam ③); nil disables it.
  module RagServer
    DESCRIPTIONS = {
      "rag_search" => "FTS5 search over engagement observations and agent records. " \
                      "Optional filters: kind, source, method.",
      "rag_get" => "Fetch one observation or record by entity and id.",
      "rag_write" => "Store an agent hypothesis/reasoning/finding/summary; cite the " \
                     "observations and records it was derived from. Returns its id.",
      "rag_hydrate" => "Fetch full content for an observation whose body was omitted, " \
                       "from Weasel by stable source id, persisting it before returning."
    }.freeze

    def self.tool_descriptions
      DESCRIPTIONS.map { |name, description| { name: name, description: description } }
    end

    def self.build(store, hydrator: nil, name: "fizzle-rag", version: "0.1.0")
      server = MCP::Server.new(name: name, version: version)

      server.define_tool(
        name: "rag_search",
        description: DESCRIPTIONS.fetch("rag_search"),
        input_schema: {
          properties: {
            query: { type: "string" },
            kind: { type: "string" },
            source: { type: "string" },
            method: { type: "string" }
          },
          required: %w[query]
        }
      ) do |server_context:, **args|
        results = store.search(args[:query], kind: args[:kind], source: args[:source], method: args[:method])
        text_response(results)
      end

      server.define_tool(
        name: "rag_get",
        description: DESCRIPTIONS.fetch("rag_get"),
        input_schema: {
          properties: {
            entity: { type: "string", enum: %w[observation record] },
            id: { type: "integer" }
          },
          required: %w[entity id]
        }
      ) do |server_context:, **args|
        value = args[:entity] == "observation" ? store.get_observation(args[:id]) : store.get_record(args[:id])
        text_response(value)
      end

      server.define_tool(
        name: "rag_write",
        description: DESCRIPTIONS.fetch("rag_write"),
        input_schema: {
          properties: {
            kind: { type: "string" },
            producer: { type: "string" },
            body: { type: "string" },
            cites_observations: { type: "array", items: { type: "integer" } },
            cites_records: { type: "array", items: { type: "integer" } }
          },
          required: %w[kind producer body]
        }
      ) do |server_context:, **args|
        id = store.write_record(
          kind: args[:kind], producer: args[:producer], body: args[:body],
          cites_observations: args[:cites_observations] || [],
          cites_records: args[:cites_records] || []
        )
        text_response({ id: id })
      end

      server
    end

    def self.text_response(value)
      MCP::Tool::Response.new([{ type: "text", text: JSON.generate(value) }])
    end
  end
end
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `bundle exec rspec spec/mcp/rag_server_spec.rb`
Expected: PASS (3 examples).

- [ ] **Step 6: Commit**

```bash
git add Gemfile Gemfile.lock lib/mcp/rag_server.rb spec/mcp/rag_server_spec.rb
git commit -m "feat(mcp): RAG server with rag_search/rag_get/rag_write"
```

---

### Task 2: In-process agent client

Adds the mutex-serialized in-process client the harness/agents use, so concurrent sub-agent threads never interleave a JSON-RPC frame.

**Files:**
- Create: `lib/mcp/rag_agent_client.rb`
- Test: `spec/mcp/rag_agent_client_spec.rb`

**Interfaces:**
- Consumes: `Mcp::RagServer.build`.
- Produces:
  - `Mcp::RagAgentClient.new(server)`.
  - `#search(query, kind: nil, source: nil, method: nil)` → array of result hashes (string keys).
  - `#get(entity, id)` → hash or `nil`.
  - `#write(kind:, producer:, body:, cites_observations: [], cites_records: [])` → integer id.

- [ ] **Step 1: Write the failing test**

`spec/mcp/rag_agent_client_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe Mcp::RagAgentClient do
  subject(:client) { described_class.new(Mcp::RagServer.build(store)) }

  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  it "round-trips a write, search, and get" do
    id = client.write(kind: "finding", producer: "agent", body: "IDOR on /orders/{id}")

    expect(id).to be_a(Integer)
    expect(client.search("IDOR").map { |r| r["entity"] }).to include("record")
    expect(client.get("record", id)).to include("body" => "IDOR on /orders/{id}")
  end

  it "serializes concurrent writes without interleaving" do
    threads = 10.times.map do |i|
      Thread.new { client.write(kind: "reasoning", producer: "agent", body: "note #{i}") }
    end
    ids = threads.map(&:value)

    expect(ids.uniq.size).to eq(10)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/mcp/rag_agent_client_spec.rb`
Expected: FAIL — `cannot load such file -- mcp/rag_agent_client`.

- [ ] **Step 3: Write the client**

`lib/mcp/rag_agent_client.rb`:

```ruby
# frozen_string_literal: true

require "json"

module Mcp
  # The harness/agent path to the RAG — only through the MCP tools (spec §3, §6).
  # Issues JSON-RPC tools/call to an MCP::Server over the in-process transport
  # (MCP::Server#handle_json), serialised with a mutex so concurrent sub-agent
  # threads never interleave a request frame.
  class RagAgentClient
    def initialize(server)
      @server = server
      @mutex = Mutex.new
      @id = 0
    end

    def search(query, kind: nil, source: nil, method: nil)
      call("rag_search", { query: query, kind: kind, source: source, method: method }.compact)
    end

    def get(entity, id)
      call("rag_get", entity: entity, id: id)
    end

    def write(kind:, producer:, body:, cites_observations: [], cites_records: [])
      call("rag_write", kind: kind, producer: producer, body: body,
                        cites_observations: cites_observations, cites_records: cites_records)["id"]
    end

    def hydrate(observation_id)
      call("rag_hydrate", observation_id: observation_id)
    end

    private

    def call(name, arguments)
      @mutex.synchronize do
        @id += 1
        request = { jsonrpc: "2.0", id: @id, method: "tools/call",
                    params: { name: name, arguments: arguments } }
        response = JSON.parse(@server.handle_json(JSON.generate(request)))
        raise "MCP error calling #{name}: #{response['error']}" if response["error"]

        JSON.parse(response.dig("result", "content", 0, "text"))
      end
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/mcp/rag_agent_client_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/mcp/rag_agent_client.rb spec/mcp/rag_agent_client_spec.rb
git commit -m "feat(mcp): mutex-serialized in-process RAG agent client"
```

---

### Task 3: Live hydration (seam ③)

Adds `rag_hydrate` plus the store method it persists through. An agent asks for a body absent from the RAG; the server fetches it from Weasel via an injected `hydrator` port, persists it into the observation, and returns the merged observation.

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Modify: `lib/mcp/rag_server.rb`
- Test: `spec/rag/engagement_store_spec.rb`
- Test: `spec/mcp/rag_hydrate_spec.rb`

**Interfaces:**
- Consumes: `Rag::EngagementStore#get_observation`; the injected `hydrator`.
- Produces:
  - `Rag::EngagementStore#merge_observation_content(id, text: nil, content_type: nil, status: nil)` → the updated observation hash, or `nil` if the id is unknown. Only non-nil arguments overwrite; text changes reindex FTS.
  - Tool `rag_hydrate{observation_id}` → JSON of the merged observation. The `hydrator` responds to `call(source:, source_type:, source_id:)` → `{ text:, content_type:, status: }` or `nil`. A `nil` hydrator (unconfigured) returns a JSON error `{ "error": "hydration unavailable" }`; a hydrator returning `nil` (nothing to fetch) returns the observation unchanged.

- [ ] **Step 1: Write the failing store test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "hydration" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  let(:observation_id) do
    surface = store.upsert_surface(method: "GET", route_pattern: "/js/app.js", param_shape: "")
    store.upsert_observation(
      source: "weasel", source_type: "Response", source_id: "resp-9",
      source_revision: 1, surface_id: surface, url: "/js/app.js", method: "GET",
      content_type: "application/javascript", text: nil
    )
  end

  it "merges fetched content and makes it searchable" do
    merged = store.merge_observation_content(observation_id, text: "var secret = 1", status: 200)

    expect(merged[:text]).to eq("var secret = 1")
    expect(merged[:status]).to eq(200)
    expect(store.search("secret").map { |r| r[:id] }).to include(observation_id)
  end

  it "returns nil for an unknown id" do
    expect(store.merge_observation_content(9999, text: "x")).to be_nil
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e hydration`
Expected: FAIL — `undefined method 'merge_observation_content'`.

- [ ] **Step 3: Add the store method**

In `lib/rag/engagement_store.rb`, add after `get_observation`:

```ruby
def merge_observation_content(id, text: nil, content_type: nil, status: nil)
  current = get_observation(id)
  return nil unless current

  new_text = text.nil? ? current[:text] : text
  @db.execute(
    "UPDATE observation SET text = ?, content_type = ?, status = ? WHERE id = ?",
    [new_text,
     content_type.nil? ? current[:content_type] : content_type,
     status.nil? ? current[:status] : status,
     id]
  )
  reindex_observation(id, new_text)
  get_observation(id)
end
```

- [ ] **Step 4: Run the store test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e hydration`
Expected: PASS.

- [ ] **Step 5: Write the failing hydrate-tool test**

`spec/mcp/rag_hydrate_spec.rb`:

```ruby
# frozen_string_literal: true

require "json"
require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe "rag_hydrate" do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  let(:observation_id) do
    surface = store.upsert_surface(method: "GET", route_pattern: "/js/app.js", param_shape: "")
    store.upsert_observation(
      source: "weasel", source_type: "Response", source_id: "resp-9",
      source_revision: 1, surface_id: surface, url: "/js/app.js", method: "GET", text: nil
    )
  end

  it "fetches, persists, and returns the merged observation" do
    hydrator = lambda do |source:, source_type:, source_id:|
      expect([source, source_type, source_id]).to eq(["weasel", "Response", "resp-9"])
      { text: "var secret = 1", content_type: "application/javascript", status: 200 }
    end
    client = Mcp::RagAgentClient.new(Mcp::RagServer.build(store, hydrator: hydrator))

    result = client.hydrate(observation_id)

    expect(result).to include("text" => "var secret = 1", "status" => 200)
    expect(store.get_observation(observation_id)[:text]).to eq("var secret = 1")
  end

  it "reports unavailable when no hydrator is configured" do
    client = Mcp::RagAgentClient.new(Mcp::RagServer.build(store))

    expect(client.hydrate(observation_id)).to eq("error" => "hydration unavailable")
  end
end
```

- [ ] **Step 6: Run the test to verify it fails**

Run: `bundle exec rspec spec/mcp/rag_hydrate_spec.rb`
Expected: FAIL — `Method not found` / unknown tool `rag_hydrate`.

- [ ] **Step 7: Add the rag_hydrate tool**

In `lib/mcp/rag_server.rb`, inside `build`, before `server` is returned:

```ruby
server.define_tool(
  name: "rag_hydrate",
  description: DESCRIPTIONS.fetch("rag_hydrate"),
  input_schema: {
    properties: { observation_id: { type: "integer" } },
    required: %w[observation_id]
  }
) do |server_context:, **args|
  if hydrator.nil?
    text_response({ error: "hydration unavailable" })
  else
    obs = store.get_observation(args[:observation_id])
    if obs.nil?
      text_response({ error: "unknown observation" })
    else
      fetched = hydrator.call(source: obs[:source], source_type: obs[:source_type], source_id: obs[:source_id])
      if fetched.nil?
        text_response(obs)
      else
        merged = store.merge_observation_content(
          args[:observation_id],
          text: fetched[:text], content_type: fetched[:content_type], status: fetched[:status]
        )
        text_response(merged)
      end
    end
  end
end
```

- [ ] **Step 8: Run the test to verify it passes**

Run: `bundle exec rspec spec/mcp/rag_hydrate_spec.rb`
Expected: PASS.

- [ ] **Step 9: Commit**

```bash
git add lib/rag/engagement_store.rb lib/mcp/rag_server.rb spec/rag/engagement_store_spec.rb spec/mcp/rag_hydrate_spec.rb
git commit -m "feat(mcp): rag_hydrate live-hydration tool persisting into observations"
```

---

### Task 4: Standalone stdio server binary

Adds `bin/fizzle-rag-mcp` so the RAG's MCP interface can be run and inspected on its own, over a real stdio transport.

**Files:**
- Create: `bin/fizzle-rag-mcp`
- Test: `spec/bin/fizzle_rag_mcp_spec.rb`

**Interfaces:**
- Consumes: `Mcp::RagServer.build`, `MCP::Server::Transports::StdioTransport`.
- Produces: an executable that opens a stdio MCP server over a store at `ARGV[0]` (or `:memory:`).

- [ ] **Step 1: Write the failing test**

`spec/bin/fizzle_rag_mcp_spec.rb` drives the binary over stdio with a real JSON-RPC frame:

```ruby
# frozen_string_literal: true

require "open3"
require "json"

RSpec.describe "bin/fizzle-rag-mcp" do
  it "responds to a tools/list request over stdio" do
    bin = File.expand_path("../../bin/fizzle-rag-mcp", __dir__)
    request = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/list", params: {})

    out, _err, status = Open3.capture3("ruby", bin, stdin_data: "#{request}\n")

    response = JSON.parse(out.lines.first)
    tool_names = response.dig("result", "tools").map { |t| t["name"] }
    expect(tool_names).to include("rag_search", "rag_get", "rag_write", "rag_hydrate")
    expect(status).to be_success
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/bin/fizzle_rag_mcp_spec.rb`
Expected: FAIL — binary does not exist / non-zero exit.

- [ ] **Step 3: Write the binary**

`bin/fizzle-rag-mcp`:

```ruby
#!/usr/bin/env ruby
# frozen_string_literal: true

# Standalone stdio MCP server fronting a Fizzle engagement RAG store (spec §3, §6).
# The harness itself uses the in-process Mcp::RagAgentClient; this is for running
# and inspecting the RAG's MCP interface on its own.
# Usage: bin/fizzle-rag-mcp [engagement_db_path]
$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "mcp"
require "rag/engagement_store"
require "mcp/rag_server"

path = ARGV[0] || ENV["FIZZLE_ENGAGEMENT_DB"] || ":memory:"
server = Mcp::RagServer.build(Rag::EngagementStore.new(path))
MCP::Server::Transports::StdioTransport.new(server).open
```

- [ ] **Step 4: Make it executable and run the test**

Run: `chmod +x bin/fizzle-rag-mcp && bundle exec rspec spec/bin/fizzle_rag_mcp_spec.rb`
Expected: PASS.

- [ ] **Step 5: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS (all Plan 1 + Plan 2 examples green).

- [ ] **Step 6: Commit**

```bash
git add bin/fizzle-rag-mcp spec/bin/fizzle_rag_mcp_spec.rb
git commit -m "feat(mcp): standalone stdio fizzle-rag-mcp server"
```

---

## Self-review

**Spec coverage:** RAG MCP as the only agent-facing interface (Tasks 1–2, spec §3/§6); `rag_search`/`rag_get`/`rag_write` (Task 1); live hydration persisted into observations before return (Task 3, seam ③); standalone stdio server for inspection (Task 4, mirrors legwork `bin/legwork-rag-mcp`).

**Placeholder scan:** none — every step has complete code and an exact run command.

**Type consistency:** `RagServer.build(store, hydrator:)` signature is consistent across Tasks 1/3/4. The client's `hydrate` (defined in Task 2) targets the tool added in Task 3 — deliberate, and the Task 2 client test does not exercise it, so Task 2 stays green on its own. `merge_observation_content` returns the observation hash used by `rag_hydrate`. Tool result access path `result → content → 0 → text` matches legwork and is identical in server, client, and binary tests.

**Deferred / carried forward:** the real Weasel-backed hydrator (a concrete `hydrator` implementing `call(source:, source_type:, source_id:)`) is wired in Plan 4 (ingestion) / the Weasel-client work, against Weasel's source-redacted hydration contract (spec seam ③, open item). This plan proves the seam with an injected fake.
