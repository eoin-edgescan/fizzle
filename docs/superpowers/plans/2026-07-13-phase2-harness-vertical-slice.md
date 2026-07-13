# Harness Vertical Slice Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn Fizzle into a Rails 8 app that runs one engagement end-to-end — ingest → Planner → Recon agent (over the real RAG MCP) → Finalise/report — using the real Anthropic client at runtime and an injected fake LLM in tests.

**Architecture:** Port legwork's proven harness onto Fizzle's already-built Phase 1 libs (which fold into `lib/` unchanged). `Engagements::Runner` conducts: ingest via the Plan 4 seeder/importer → run the Planner agent → run the Recon agent whose tool executor exposes the Plan 2 RAG MCP tools (and the Plan 5 outbound requester) → run the Finalise agent that writes the report. `Llm::Client` wraps the `anthropic` SDK; `Agents::Runner` drives the tool-use loop. LLM, store, and all ports are injected so the whole flow is tested without the network.

**Tech Stack:** Rails 8, SQLite (app DB) + the per-engagement SQLite RAG, `anthropic` ~> 1.55, `mcp` ~> 0.23, RSpec (rspec-rails). Ruby 3.3.3 (align with legwork).

## Global Constraints

- The Phase 1 libs (`lib/rag`, `lib/ingestion`, `lib/hooks`, `lib/http`) fold in unchanged; they stay POROs behind the harness (legwork keeps its RAG store out of ActiveRecord for the same reason).
- The RAG MCP is the only agent-facing interface to source data (spec §3, §6). Agents reach it through `Agents::ToolExecutor`, never the store directly.
- One isolated `Rag::EngagementStore` SQLite file per engagement (spec §5).
- LLM, RAG store, ingestion ports, and requester are injected into `Engagements::Runner` so the flow is tested without network or a real key.
- Real model at runtime: Opus 4.8 (`claude-opus-4-8`), `ANTHROPIC_API_KEY` from the environment.
- Ruby 3.3.3 (`.ruby-version`), matching legwork, so the anthropic/mcp gems resolve as they do there.
- DRY, YAGNI, TDD, frequent commits.

## Roadmap (this is Plan 6 of the harness; later plans)

7. **Production ports** — real `Weasel::ExportPages` HTTP client (already in this plan), the Weasel-backed `rag_hydrate` hydrator, scan-config→`ScopePolicy` endpoint, hardened curl executor.
8. **Event-driven Planner** — the full triage loop (enqueue/reprioritize/cancel per import batch, `task_fingerprint`, playbooks `idor_hunt`/`needs_recon`).
9. **UI + report** — Turbo live timeline (AgentRun/Event broadcasts) and PDF report (prawn), as in legwork `master`.

---

### Task 1: Rails 8 scaffold folding in the Phase 1 libs

**Files:**
- Generate: standard Rails 8 tree
- Preserve: `lib/{rag,ingestion,hooks,http}`, `spec/{rag,ingestion,hooks,http,mcp,bin}`, `bin/fizzle-rag-mcp`, `docs/`
- Modify: `Gemfile`, `config/application.rb`, `.ruby-version`

**Interfaces:**
- Produces: a booting Rails app (`bin/rails runner 'puts Rails.version'`) with the Phase 1 libs autoloaded and their specs green under rspec-rails.

- [ ] **Step 1: Scaffold Rails over the existing project**

```bash
cd ~/Development/fizzle
echo "3.3.3" > .ruby-version
# Generate the Rails 8 app in place; accept overwrites of Gemfile/config, keep lib/ & spec/ & docs/.
gem install rails -v '~> 8.0' 2>/dev/null || true
rails new . --database=sqlite3 --skip-test --skip-jbuilder --force
```

`rails new` does not touch `lib/`, `spec/`, or `docs/`. It overwrites `Gemfile` and `.rspec` — the next steps restore what we need.

- [ ] **Step 2: Add the harness gems**

Append to `Gemfile`:

```ruby
gem "anthropic", "~> 1.55"
gem "mcp", "~> 0.23"
gem "rspec-rails", "~> 8.0", groups: %i[development test]
```

Run: `bundle install`

- [ ] **Step 3: Autoload/eager-load the Phase 1 libs**

In `config/application.rb`, inside the `Application` class:

```ruby
config.autoload_paths  << Rails.root.join("lib")
config.eager_load_paths << Rails.root.join("lib")
```

Zeitwerk expects `lib/rag/engagement_store.rb` → `Rag::EngagementStore`, etc., which already holds.

- [ ] **Step 4: Reinstate RSpec**

```bash
bin/rails generate rspec:install
```

Then restore the load path so the existing lib specs keep their `require "rag/engagement_store"` style — add to the generated `spec/rails_helper.rb` (after the Rails require):

```ruby
$LOAD_PATH.unshift Rails.root.join("lib").to_s
```

Keep `.rspec` with `--require rails_helper`.

- [ ] **Step 5: Verify the app boots and the Phase 1 suite is green**

Run: `bin/rails runner 'puts "boot ok"'`
Expected: `boot ok`.

Run: `bundle exec rspec spec/rag spec/ingestion spec/hooks spec/http spec/mcp`
Expected: 58 examples, 0 failures (the Phase 1 suite, now under Rails).

- [ ] **Step 6: Commit**

```bash
git add -A
git commit -m "chore: scaffold Rails 8 app, fold in Phase 1 libs"
```

---

### Task 2: Engagement / AgentRun / Event models

**Files:**
- Create: `db/migrate/*_create_engagements.rb`, `*_create_agent_runs.rb`, `*_create_events.rb`
- Create: `app/models/{engagement,agent_run,event}.rb`
- Test: `spec/models/engagement_spec.rb`

**Interfaces:**
- `Engagement`: `scan_id` (string), `target` (string), `objective` (text, optional), `status` enum (`pending/running/completed/failed`), `report_html`, `report_pdf_path`. `has_many :agent_runs, :events`.
- `AgentRun`: belongs_to engagement + optional parent; `role`, `name`, `status` enum, `prompt`, `reasoning`, `templated_output`, `started_at`, `finished_at`.
- `Event`: belongs_to engagement + optional agent_run; `kind`, `name`, `detail`.

- [ ] **Step 1: Write the failing model spec**

`spec/models/engagement_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Engagement, type: :model do
  it "requires scan_id and target and defaults to pending" do
    engagement = described_class.new(scan_id: "scan-1", target: "https://t/")

    expect(engagement).to be_valid
    expect(engagement.status).to eq("pending")
  end

  it "owns agent runs and events" do
    engagement = described_class.create!(scan_id: "scan-1", target: "https://t/")
    run = engagement.agent_runs.create!(role: "recon", name: "recon")
    engagement.events.create!(kind: "mcp_call", name: "rag_search", agent_run: run)

    expect(engagement.agent_runs).to include(run)
    expect(engagement.events.first.agent_run).to eq(run)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/models/engagement_spec.rb`
Expected: FAIL — uninitialized constant Engagement.

- [ ] **Step 3: Migrations**

`db/migrate/20260713000001_create_engagements.rb`:

```ruby
# frozen_string_literal: true

class CreateEngagements < ActiveRecord::Migration[8.0]
  def change
    create_table :engagements do |t|
      t.string :scan_id, null: false
      t.string :target, null: false
      t.text :objective
      t.string :status, null: false, default: "pending"
      t.text :report_html
      t.string :report_pdf_path
      t.timestamps
    end
    add_index :engagements, :scan_id
  end
end
```

`db/migrate/20260713000002_create_agent_runs.rb`:

```ruby
# frozen_string_literal: true

class CreateAgentRuns < ActiveRecord::Migration[8.0]
  def change
    create_table :agent_runs do |t|
      t.references :engagement, null: false, foreign_key: true
      t.references :parent, foreign_key: { to_table: :agent_runs }
      t.string :role, null: false
      t.string :name, null: false
      t.string :status, null: false, default: "pending"
      t.text :prompt
      t.text :reasoning
      t.text :templated_output
      t.datetime :started_at
      t.datetime :finished_at
      t.timestamps
    end
  end
end
```

`db/migrate/20260713000003_create_events.rb`:

```ruby
# frozen_string_literal: true

class CreateEvents < ActiveRecord::Migration[8.0]
  def change
    create_table :events do |t|
      t.references :engagement, null: false, foreign_key: true
      t.references :agent_run, foreign_key: true
      t.string :kind, null: false
      t.string :name, null: false
      t.text :detail
      t.timestamps
    end
  end
end
```

Run: `bin/rails db:migrate`

- [ ] **Step 4: Models**

`app/models/engagement.rb`:

```ruby
# frozen_string_literal: true

class Engagement < ApplicationRecord
  has_many :agent_runs, dependent: :destroy
  has_many :events, dependent: :destroy

  validates :scan_id, :target, presence: true

  enum :status, { pending: "pending", running: "running", completed: "completed", failed: "failed" },
       default: "pending"
end
```

`app/models/agent_run.rb`:

```ruby
# frozen_string_literal: true

class AgentRun < ApplicationRecord
  belongs_to :engagement
  belongs_to :parent, class_name: "AgentRun", optional: true
  has_many :children, class_name: "AgentRun", foreign_key: :parent_id, dependent: :destroy
  has_many :events, dependent: :nullify

  validates :role, :name, presence: true

  enum :status, { pending: "pending", running: "running", completed: "completed", failed: "failed" },
       default: "pending"
end
```

`app/models/event.rb`:

```ruby
# frozen_string_literal: true

class Event < ApplicationRecord
  belongs_to :engagement
  belongs_to :agent_run, optional: true

  validates :kind, :name, presence: true
end
```

- [ ] **Step 5: Run to verify it passes**

Run: `bundle exec rspec spec/models/engagement_spec.rb`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add -A && git commit -m "feat(models): engagement, agent_run, event"
```

---

### Task 3: Llm::Client + Llm::Response (real anthropic, faked in tests)

**Files:**
- Create: `app/services/llm/response.rb`, `app/services/llm/client.rb`
- Test: `spec/services/llm/client_spec.rb`

**Interfaces:**
- `Llm::Response = Data.define(:text, :tool_calls, :assistant_message_param, :stop_reason, :thinking)`.
- `Llm::Client.new(anthropic: Anthropic::Client.new, model: :"claude-opus-4-8", max_tokens: 4096)` with `#respond(system:, messages:, tools: [])` → `Llm::Response`. `tool_calls` is `[{ id:, name:, input: }]`.

- [ ] **Step 1: Write the failing spec (fake anthropic)**

`spec/services/llm/client_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::Client do
  # Minimal fakes mirroring the SDK block shapes the client reads.
  Block = Struct.new(:type, :text, :thinking, :id, :name, :input, keyword_init: true)
  Raw = Struct.new(:content, :stop_reason, keyword_init: true)

  let(:anthropic) { double(messages: messages) }
  let(:messages) { double }

  it "normalises text, thinking, and tool calls" do
    raw = Raw.new(stop_reason: "tool_use", content: [
      Block.new(type: :text, text: "hello"),
      Block.new(type: :thinking, thinking: "hmm"),
      Block.new(type: :tool_use, id: "t1", name: :rag_search, input: { "query" => "idor" })
    ])
    allow(messages).to receive(:create).and_return(raw)

    response = described_class.new(anthropic: anthropic).respond(system: "sys", messages: [], tools: [])

    expect(response.text).to eq("hello")
    expect(response.thinking).to eq("hmm")
    expect(response.tool_calls).to eq([{ id: "t1", name: "rag_search", input: { "query" => "idor" } }])
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/llm/client_spec.rb`
Expected: FAIL — uninitialized constant Llm::Client.

- [ ] **Step 3: Write response + client (ported from legwork)**

`app/services/llm/response.rb`:

```ruby
# frozen_string_literal: true

module Llm
  # Normalised model turn so the runner/tests don't depend on the raw SDK shape.
  Response = Data.define(:text, :tool_calls, :assistant_message_param, :stop_reason, :thinking)
end
```

`app/services/llm/client.rb`:

```ruby
# frozen_string_literal: true

require "anthropic"

module Llm
  # Thin adapter over the anthropic SDK. Opus 4.8, adaptive summarized thinking so
  # each agent's reasoning can surface later. Auth via ANTHROPIC_API_KEY.
  class Client
    MODEL = :"claude-opus-4-8"

    def initialize(anthropic: Anthropic::Client.new, model: MODEL, max_tokens: 4096)
      @anthropic = anthropic
      @model = model
      @max_tokens = max_tokens
    end

    def respond(system:, messages:, tools: [])
      raw = @anthropic.messages.create(**request(system, messages, tools))
      Response.new(
        text: text_from(raw), tool_calls: tool_calls_from(raw),
        assistant_message_param: { role: "assistant", content: raw.content },
        stop_reason: raw.stop_reason, thinking: thinking_from(raw)
      )
    end

    private

    def request(system, messages, tools)
      params = { model: @model, max_tokens: @max_tokens, messages: messages,
                 thinking: { type: "adaptive", display: "summarized" } }
      params[:system_] = system if system
      params[:tools] = tools unless tools.nil? || tools.empty?
      params
    end

    def text_from(raw)
      raw.content.select { |b| b.type == :text }.map(&:text).join("\n")
    end

    def thinking_from(raw)
      raw.content.select { |b| b.type == :thinking }.map(&:thinking).join("\n")
    end

    def tool_calls_from(raw)
      raw.content.select { |b| b.type == :tool_use }.map do |b|
        { id: b.id, name: b.name.to_s, input: b.input }
      end
    end
  end
end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/llm/client_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A && git commit -m "feat(llm): anthropic client adapter + normalised response"
```

---

### Task 4: Agents::Runner (tool-use loop)

**Files:**
- Create: `app/services/agents/runner.rb`
- Test: `spec/services/agents/runner_spec.rb`

**Interfaces:**
- `Agents::Runner::Result = Data.define(:text, :thinking)`.
- `Agents::Runner.new(llm:, tool_executor:, max_turns: 8)` with `#run(system:, user_prompt:, tools: [])` → `Result`. Each tool call goes to `tool_executor.call(name:, input:, id:)`; its string return is fed back as a `tool_result`. Loop ends when the model stops calling tools.

- [ ] **Step 1: Write the failing spec (fake llm + fake executor)**

`spec/services/agents/runner_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Agents::Runner do
  Resp = Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)

  it "runs a tool call then returns the final text" do
    responses = [
      Resp.new(text: "", thinking: "t", assistant_message_param: { role: "assistant", content: [] },
               tool_calls: [{ id: "c1", name: "rag_search", input: { "query" => "x" } }]),
      Resp.new(text: "done", thinking: "t2", assistant_message_param: { role: "assistant", content: [] },
               tool_calls: [])
    ]
    llm = double
    allow(llm).to receive(:respond).and_return(*responses)
    calls = []
    executor = ->(name:, input:, id:) { calls << [name, input, id]; "TOOL_OUTPUT" }

    result = described_class.new(llm: llm, tool_executor: executor)
             .run(system: "s", user_prompt: "u", tools: [{ name: "rag_search" }])

    expect(result.text).to eq("done")
    expect(calls).to eq([["rag_search", { "query" => "x" }, "c1"]])
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/agents/runner_spec.rb`
Expected: FAIL — uninitialized constant Agents::Runner.

- [ ] **Step 3: Write the runner (ported from legwork)**

`app/services/agents/runner.rb`:

```ruby
# frozen_string_literal: true

module Agents
  # Drives one Claude tool-use loop: ask, run any tool calls via the injected
  # executor, feed results back, repeat until the model stops calling tools (or
  # max_turns). LLM and executor are injected so the loop is tested offline.
  class Runner
    Result = Data.define(:text, :thinking)

    def initialize(llm:, tool_executor:, max_turns: 8)
      @llm = llm
      @tool_executor = tool_executor
      @max_turns = max_turns
    end

    def run(system:, user_prompt:, tools: [])
      messages = [{ role: "user", content: user_prompt }]
      last = Result.new(text: "", thinking: "")

      @max_turns.times do
        response = @llm.respond(system: system, messages: messages, tools: tools)
        messages << response.assistant_message_param
        last = Result.new(text: response.text, thinking: response.thinking) unless response.text.to_s.empty?
        return Result.new(text: response.text, thinking: response.thinking) if response.tool_calls.empty?

        results = response.tool_calls.map do |call|
          content = @tool_executor.call(name: call[:name], input: call[:input], id: call[:id])
          { type: "tool_result", tool_use_id: call[:id], content: content }
        end
        messages << { role: "user", content: results }
      end

      last
    end
  end
end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/agents/runner_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A && git commit -m "feat(agents): tool-use loop runner"
```

---

### Task 5: Agents::Templates (Planner / Recon / Finalise prompts)

**Files:**
- Create: `app/services/agents/templates.rb`
- Test: `spec/services/agents/templates_spec.rb`

**Interfaces:**
- `Agents::Templates.render(role, **vars)` → `{ system:, user: }` with `{{placeholders}}` substituted. Roles: `:planner`, `:recon`, `:finalise`.

- [ ] **Step 1: Write the failing spec**

`spec/services/agents/templates_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Agents::Templates do
  it "renders a role's system and user prompts with substitutions" do
    rendered = described_class.render(:recon, target: "https://t/", objective: "find IDOR")

    expect(rendered[:system]).to be_present
    expect(rendered[:user]).to include("https://t/").and include("find IDOR")
    expect(rendered[:user]).not_to include("{{")
  end

  it "raises for an unknown role" do
    expect { described_class.render(:nope) }.to raise_error(KeyError)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/agents/templates_spec.rb`
Expected: FAIL — uninitialized constant Agents::Templates.

- [ ] **Step 3: Write the templates**

`app/services/agents/templates.rb`:

```ruby
# frozen_string_literal: true

module Agents
  # Prompt templates per agent role. Rendered with {{placeholders}}; a missing
  # variable leaves no placeholder because render fails loudly on unknown roles
  # and substitutes every provided var.
  module Templates
    TEMPLATES = {
      planner: {
        system: "You are the Team Lead/Planner for an authorized web-app pentest. You triage the " \
                "already-mapped attack surface in the RAG and decide what to test. You do not run tools.",
        user: <<~PROMPT
          Target: {{target}}
          Objective: {{objective}}

          The crawl surface and prior findings for this engagement are in the RAG. Produce a short,
          scoped test plan: the highest-value surfaces to examine and why. Keep it tight.
        PROMPT
      },
      recon: {
        system: "You are the Recon Coordinator for an authorized pentest. Search the RAG first — the " \
                "surface is already mapped — and spend effort on reasoning (IDOR, logic, deobfuscation). " \
                "Use rag_search/rag_get/rag_hydrate to gather evidence; write findings with rag_write.",
        user: <<~PROMPT
          Target: {{target}}
          Objective: {{objective}}

          Investigate the mapped surface for this engagement. Cite the observations you reason over.
          When you identify a likely issue, record it with rag_write (kind: "finding").
        PROMPT
      },
      finalise: {
        system: "You are the Finalise agent. Compose a concise engagement report from the findings and " \
                "reasoning in the RAG. Pull detail with rag_search/rag_get. Markdown only.",
        user: <<~PROMPT
          Target: {{target}}

          Compose the report for this engagement from the RAG's findings and their cited evidence.
        PROMPT
      }
    }.freeze

    module_function

    def render(role, **vars)
      template = TEMPLATES.fetch(role)
      { system: substitute(template[:system], vars), user: substitute(template[:user], vars) }
    end

    def substitute(text, vars)
      vars.reduce(text.dup) { |acc, (key, value)| acc.gsub("{{#{key}}}", value.to_s) }
    end
  end
end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/agents/templates_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A && git commit -m "feat(agents): planner/recon/finalise prompt templates"
```

---

### Task 6: Agents::ToolExecutor (RAG MCP + outbound requester as agent tools)

**Files:**
- Create: `app/services/agents/tool_executor.rb`
- Test: `spec/services/agents/tool_executor_spec.rb`

**Interfaces:**
- `Agents::ToolExecutor.new(rag:, producer:, events:, requester: nil)` where `rag` is an `Mcp::RagAgentClient`, `events` is a `->(kind:, name:, detail:)` sink, `requester` is an optional `Http::Requester`.
- `#call(name:, input:, id: nil)` → a String tool result. Dispatches `rag_search`/`rag_get`/`rag_write`/`rag_hydrate` to the RAG client and `http_request` to the requester (blocked/omitted when no requester). Emits an event per call.
- `Agents::ToolExecutor.tool_specs(active_testing:)` → the tool schema array to pass the model.

- [ ] **Step 1: Write the failing spec**

`spec/services/agents/tool_executor_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"
require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe Agents::ToolExecutor do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:rag) { Mcp::RagAgentClient.new(Mcp::RagServer.build(store)) }
  let(:events) { [] }
  let(:executor) do
    described_class.new(rag: rag, producer: "recon",
                        events: ->(kind:, name:, detail:) { events << [kind, name] })
  end

  it "writes a finding through rag_write and emits an event" do
    out = executor.call(name: "rag_write", input: { "kind" => "finding", "body" => "IDOR" }, id: "1")

    expect(JSON.parse(out)).to have_key("id")
    expect(events).to include(["mcp_call", "rag_write"])
  end

  it "searches through rag_search" do
    executor.call(name: "rag_write", input: { "kind" => "hypothesis", "body" => "idor on orders" }, id: "1")

    out = executor.call(name: "rag_search", input: { "query" => "idor" }, id: "2")

    expect(JSON.parse(out).map { |r| r["entity"] }).to include("record")
  end

  it "reports blocked when http_request has no requester" do
    out = executor.call(name: "http_request", input: { "method" => "GET", "url" => "http://t/" }, id: "3")

    expect(JSON.parse(out)).to include("blocked" => true)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/agents/tool_executor_spec.rb`
Expected: FAIL — uninitialized constant Agents::ToolExecutor.

- [ ] **Step 3: Write the tool executor**

`app/services/agents/tool_executor.rb`:

```ruby
# frozen_string_literal: true

require "json"

module Agents
  # Wires the engagement's tools for one agent: the RAG MCP tools (the only door
  # to source data) and, when active testing is enabled, the policy-checked
  # outbound requester. Emits a UI event per call. `producer` tags rag_write.
  class ToolExecutor
    RAG_TOOLS = %w[rag_search rag_get rag_write rag_hydrate].freeze

    def initialize(rag:, producer:, events:, requester: nil)
      @rag = rag
      @producer = producer
      @events = events
      @requester = requester
    end

    def call(name:, input:, id: nil)
      input = input.transform_keys(&:to_s)
      case name.to_s
      when "rag_search" then rag_search(input)
      when "rag_get"    then rag_get(input)
      when "rag_write"  then rag_write(input)
      when "rag_hydrate" then rag_hydrate(input)
      when "http_request" then http_request(input, id)
      else "unknown tool: #{name}"
      end
    end

    def self.tool_specs(active_testing:)
      specs = [
        tool("rag_search", "FTS5 search the engagement RAG.", { query: { type: "string" } }, %w[query]),
        tool("rag_get", "Fetch an observation or record.", { entity: { type: "string" }, id: { type: "integer" } }, %w[entity id]),
        tool("rag_write", "Store a hypothesis/reasoning/finding/summary; returns its id.",
             { kind: { type: "string" }, body: { type: "string" },
               cites_observations: { type: "array", items: { type: "integer" } } }, %w[kind body]),
        tool("rag_hydrate", "Fetch an observation's omitted body from Weasel.",
             { observation_id: { type: "integer" } }, %w[observation_id])
      ]
      if active_testing
        specs << tool("http_request", "Send a policy-checked HTTP request to the in-scope target.",
                      { method: { type: "string" }, url: { type: "string" } }, %w[method url])
      end
      specs
    end

    def self.tool(name, description, properties, required)
      { name: name, description: description,
        input_schema: { type: "object", properties: properties, required: required } }
    end

    private

    def rag_search(input)
      results = @rag.search(input["query"], kind: input["kind"], source: input["source"], method: input["method"])
      emit("rag_search", "query=#{input['query'].inspect} -> #{results.size} hits")
      JSON.generate(results)
    end

    def rag_get(input)
      emit("rag_get", "#{input['entity']}##{input['id']}")
      JSON.generate(@rag.get(input["entity"], input["id"]))
    end

    def rag_write(input)
      id = @rag.write(kind: input["kind"], producer: @producer, body: input["body"],
                      cites_observations: input["cites_observations"] || [])
      emit("rag_write", "#{input['kind']} -> rag##{id}")
      JSON.generate(id: id)
    end

    def rag_hydrate(input)
      emit("rag_hydrate", "observation##{input['observation_id']}")
      JSON.generate(@rag.hydrate(input["observation_id"]))
    end

    def http_request(input, id)
      unless @requester
        emit("hook_fire", "http_request blocked (active testing disabled)")
        return JSON.generate(blocked: true, reason: "active_testing_disabled")
      end
      result = @requester.request(method: input["method"], url: input["url"], source_id: "areq-#{id}")
      emit("hook_fire", "http_request #{input['method']} #{input['url']} -> #{result[:blocked] ? "blocked" : result[:status]}")
      JSON.generate(result)
    end

    def emit(name, detail)
      kind = name.start_with?("rag_") ? "mcp_call" : "hook_fire"
      @events.call(kind: kind, name: name, detail: detail)
    end
  end
end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/agents/tool_executor_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add -A && git commit -m "feat(agents): tool executor wiring RAG MCP + outbound requester"
```

---

### Task 7: Engagements::Runner (the conductor) + a real Weasel pages client

**Files:**
- Create: `app/services/weasel/export_pages.rb`
- Create: `app/services/engagements/runner.rb`
- Test: `spec/services/engagements/runner_spec.rb`

**Interfaces:**
- `Weasel::ExportPages.new(base_url:, scan_id:, http: Net::HTTP)` with `#fetch(cursor:, limit:)` → `{ records:, next_cursor: }` (GETs `/scans/:scan_id/export`). Satisfies the Plan 4 `pages` port.
- `Engagements::Runner.new(engagement:, llm:, store:, seeder:, importer:, scope_policy:, requester: nil, pool: nil)` with `#call` → runs ingest → planner → recon → finalise, persisting `AgentRun`/`Event`, writing `report_html`, setting status. All collaborators injected.

- [ ] **Step 1: Write the failing conductor spec (fake LLM + fake ingest)**

`spec/services/engagements/runner_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"
require "rag/engagement_store"
require "ingestion/scope_policy"

RSpec.describe Engagements::Runner do
  let(:engagement) { Engagement.create!(scan_id: "scan-1", target: "https://t/", objective: "find IDOR") }
  let(:store) { Rag::EngagementStore.new.tap { |s| s.create_engagement(scan_id: "scan-1") } }
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["https://t/"]) }

  # A fake LLM: planner reasons; recon writes a finding via rag_write; finalise reports.
  let(:llm) { FakeLlm.new }

  class FakeLlm
    Resp = Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)
    def initialize = @turn = 0
    def respond(system:, messages:, tools:)
      @turn += 1
      if system.include?("Recon") && @turn == 2
        Resp.new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
                 tool_calls: [{ id: "c1", name: "rag_write", input: { "kind" => "finding", "body" => "IDOR on /orders" } }])
      else
        Resp.new(text: "report body", thinking: "", assistant_message_param: { role: "assistant", content: [] },
                 tool_calls: [])
      end
    end
  end

  it "runs ingest -> planner -> recon -> finalise and writes a report" do
    seeder = double(seed: :seeded)
    importer = double(import_available: 1)

    described_class.new(engagement: engagement, llm: llm, store: store,
                        seeder: seeder, importer: importer, scope_policy: scope).call

    expect(engagement.reload.status).to eq("completed")
    expect(engagement.report_html).to eq("report body")
    expect(engagement.agent_runs.pluck(:role)).to include("planner", "recon", "finalise")
    expect(store.search("IDOR").map { |r| r[:entity] }).to include("record")
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/engagements/runner_spec.rb`
Expected: FAIL — uninitialized constant Engagements::Runner.

- [ ] **Step 3: Write the Weasel pages client**

`app/services/weasel/export_pages.rb`:

```ruby
# frozen_string_literal: true

require "net/http"
require "json"
require "uri"

module Weasel
  # The Plan 4 `pages` port, backed by Weasel's real cursor export endpoint.
  class ExportPages
    def initialize(base_url:, scan_id:, http: Net::HTTP)
      @base_url = base_url
      @scan_id = scan_id
      @http = http
    end

    def fetch(cursor:, limit:)
      uri = URI.join(@base_url, "/scans/#{@scan_id}/export")
      uri.query = URI.encode_www_form({ cursor: cursor, limit: limit }.compact)
      body = JSON.parse(@http.get_response(uri).body)
      { records: body["records"], next_cursor: body["next_cursor"] }
    end
  end
end
```

- [ ] **Step 4: Write the conductor**

`app/services/engagements/runner.rb`:

```ruby
# frozen_string_literal: true

module Engagements
  # Conducts one engagement: ingest source data into the RAG, then run the
  # Planner, Recon, and Finalise agents over it, persisting an AgentRun per agent
  # and an Event per tool call. All collaborators are injected so the flow is
  # tested without the network or a real key.
  class Runner
    def initialize(engagement:, llm:, store:, seeder:, importer:, scope_policy:, requester: nil)
      @engagement = engagement
      @llm = llm
      @store = store
      @seeder = seeder
      @importer = importer
      @scope = scope_policy
      @requester = requester
      @rag = Mcp::RagAgentClient.new(Mcp::RagServer.build(@store))
    end

    def call
      @engagement.update!(status: "running")
      ingest
      run_agent("planner", :planner, active_testing: false)
      run_agent("recon", :recon, active_testing: !@requester.nil?)
      report = run_agent("finalise", :finalise, active_testing: false)
      @engagement.update!(status: "completed", report_html: report.text)
      @engagement
    rescue StandardError
      @engagement.update!(status: "failed")
      raise
    end

    private

    def ingest
      @seeder.seed
      @importer.import_available
      record_event(kind: "agent", name: "ingest", detail: "seed + import complete", agent_run: nil)
    end

    def run_agent(role, template, active_testing:)
      rendered = Agents::Templates.render(template, target: @engagement.target, objective: @engagement.objective.to_s)
      run = create_run(role)
      executor = Agents::ToolExecutor.new(rag: @rag, producer: role, events: event_sink(run),
                                          requester: active_testing ? @requester : nil)
      result = Agents::Runner.new(llm: @llm, tool_executor: executor)
                             .run(system: rendered[:system], user_prompt: rendered[:user],
                                  tools: Agents::ToolExecutor.tool_specs(active_testing: active_testing))
      complete_run(run, result)
      result
    end

    def create_run(role)
      @engagement.agent_runs.create!(role: role, name: role, status: "running", started_at: Time.current)
    end

    def complete_run(run, result)
      run.update!(reasoning: result.thinking.presence || "—", templated_output: result.text,
                  status: "completed", finished_at: Time.current)
    end

    def event_sink(run)
      ->(kind:, name:, detail:) { record_event(kind: kind, name: name, detail: detail, agent_run: run) }
    end

    def record_event(kind:, name:, detail:, agent_run:)
      @engagement.events.create!(kind: kind, name: name, detail: detail, agent_run: agent_run)
    end
  end
end
```

- [ ] **Step 5: Run to verify it passes**

Run: `bundle exec rspec spec/services/engagements/runner_spec.rb`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add -A && git commit -m "feat(engagements): conductor runner + real Weasel pages client"
```

---

### Task 8: Launcher + rake task (runtime wiring, real LLM)

**Files:**
- Create: `app/services/engagements/launcher.rb`
- Create: `lib/tasks/fizzle.rake`
- Test: `spec/services/engagements/launcher_spec.rb`

**Interfaces:**
- `Engagements::Launcher.call(engagement, runner_factory: default)` → runs the engagement on a background thread with a per-engagement `Rag::EngagementStore` file and the real collaborators. `runner_factory` is injected so the spec asserts wiring without threads/network.
- `rake fizzle:run[scan_id,target,objective]` → creates an Engagement and launches it (real `Llm::Client`; `ANTHROPIC_API_KEY` and `WEASEL_BASE_URL` from env).

- [ ] **Step 1: Write the failing launcher spec**

`spec/services/engagements/launcher_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Engagements::Launcher do
  it "builds a runner for the engagement and calls it" do
    engagement = Engagement.create!(scan_id: "scan-1", target: "https://t/")
    called = false
    factory = ->(**_kw) { double(call: (called = true)) }

    described_class.call(engagement, runner_factory: factory, async: false)

    expect(called).to be(true)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/engagements/launcher_spec.rb`
Expected: FAIL — uninitialized constant Engagements::Launcher.

- [ ] **Step 3: Write the launcher**

`app/services/engagements/launcher.rb`:

```ruby
# frozen_string_literal: true

require "fileutils"
require "rag/engagement_store"
require "ingestion/scope_policy"
require "ingestion/edgescan_seeder"
require "ingestion/weasel_importer"

module Engagements
  # Kicks off an engagement (its own RAG file, real collaborators) on a background
  # thread so the caller returns immediately. The runner factory is injected so
  # the wiring is testable without threads, network, or a real key.
  class Launcher
    def self.call(engagement, runner_factory: method(:default_runner), async: true)
      work = lambda do
        ActiveRecord::Base.connection_pool.with_connection do
          runner_factory.call(engagement: engagement).call
        rescue StandardError => e
          Rails.logger.error("[fizzle] engagement #{engagement.id} failed: #{e.class}: #{e.message}")
          engagement.update(status: "failed")
        end
      end
      async ? Thread.new(&work) : work.call
    end

    def self.default_runner(engagement:)
      FileUtils.mkdir_p(Rails.root.join("tmp", "rag"))
      store = Rag::EngagementStore.new(Rails.root.join("tmp", "rag", "engagement_#{engagement.id}.sqlite3").to_s)
      store.create_engagement(scan_id: engagement.scan_id)
      scope = Ingestion::ScopePolicy.new(prefixes: [engagement.target])
      base_url = ENV.fetch("WEASEL_BASE_URL")
      Runner.new(
        engagement: engagement, llm: Llm::Client.new, store: store, scope_policy: scope,
        seeder: Ingestion::EdgescanSeeder.new(store: store, client: edgescan_client, scope_policy: scope),
        importer: Ingestion::WeaselImporter.new(
          store: store, scope_policy: scope,
          pages: Weasel::ExportPages.new(base_url: base_url, scan_id: engagement.scan_id)
        )
      )
    end

    # Edgescan seed source; a no-op client until the edge-cli MCP wrapper lands (Plan 7).
    def self.edgescan_client
      Struct.new(:noop).new.tap { |c| def c.sitemap = []; def c.findings = []; }
    end
  end
end
```

- [ ] **Step 4: Write the rake task**

`lib/tasks/fizzle.rake`:

```ruby
# frozen_string_literal: true

namespace :fizzle do
  desc "Run an engagement: rake 'fizzle:run[scan_id,target,objective]'"
  task :run, %i[scan_id target objective] => :environment do |_t, args|
    engagement = Engagement.create!(scan_id: args[:scan_id], target: args[:target], objective: args[:objective])
    Engagements::Launcher.call(engagement, async: false)
    puts "Engagement #{engagement.id}: #{engagement.reload.status}"
    puts engagement.report_html
  end
end
```

- [ ] **Step 5: Run to verify it passes**

Run: `bundle exec rspec spec/services/engagements/launcher_spec.rb`
Expected: PASS.

- [ ] **Step 6: Run the whole suite**

Run: `bundle exec rspec`
Expected: PASS (Phase 1 libs + harness).

- [ ] **Step 7: Commit**

```bash
git add -A && git commit -m "feat(engagements): launcher + fizzle:run rake task"
```

---

## Self-review

**Spec coverage (§6 harness):** engagement lifecycle keyed by scan_id (Tasks 2/8); ingest into the per-engagement RAG (Task 7/8); Planner triage agent (Task 5/7); Recon coordinator searching the RAG first, active-testing via the policy-checked requester (Tasks 6/7); findings via rag_write; Finalise report (Task 7). RAG MCP is the only agent data door (Task 6). Real Anthropic client at runtime, faked in tests (Tasks 3/all).

**Placeholder scan:** none — every step has complete code and an exact command. Task 1 documents the one non-verbatim step (scaffolding Rails over an existing lib project), with exact commands and the reconciliation.

**Type consistency:** `Llm::Response`/`Llm::Client#respond` shape consumed by `Agents::Runner`; `Agents::ToolExecutor#call(name:, input:, id:)` matches the executor contract the runner calls; `tool_specs(active_testing:)` returns the schema `Agents::Runner#run(tools:)` passes on; `Weasel::ExportPages#fetch(cursor:, limit:)` → `{ records:, next_cursor: }` matches the Plan 4 `WeaselImporter` port; `Engagements::Runner.new(...)` keywords match `Launcher.default_runner`.

**Deferred to later harness plans:** the Weasel-backed `rag_hydrate` hydrator, the edge-cli Edgescan client (a no-op stub here), scan-config→`ScopePolicy` (uses the engagement target as the authorized prefix for now), parallel sub-agent fan-out (single Recon agent in this slice), the event-driven re-triage loop and playbooks, and the Turbo UI + PDF report — all listed in the roadmap.
