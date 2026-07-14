# Searchable Response Content + Agent Budget Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.
>
> **This plan spans two repos.** Task 1 modifies **weasel** (`~/Development/weasel`, branch `spike/weasel_mcp`, Ruby 3.3.3, RSpec + FactoryBot). Tasks 2–3 modify **fizzle** (`~/Development/fizzle`, on `main`).

**Goal:** Let Fizzle's agents actually find vulnerabilities by giving them searchable response *content* (Task 1) and enough turn/token budget to reason over it and write findings (Tasks 2–3).

**Architecture:** Weasel's export puts each response body (redacted, capped, textual-only) into the surface record's `text`, which Fizzle already FTS-indexes — so `rag_search` hits page content with no Fizzle ingestion change. Fizzle raises `Agents::Runner` `max_turns` and `Llm::Client` `max_tokens` and logs token-cap truncation.

**Tech Stack:** Ruby, RSpec; weasel (Rails, Prawn/Redactor already present), fizzle (Rails, anthropic SDK).

## Global Constraints

- Response content enters **inline in the Weasel export** as the record's `text`; Fizzle needs **no** ingestion change (spec §2, §3.2).
- Reuse `Weasel::Export::Redactor`: textual bodies only, capped (64 KB via `Feed::MAX_BODY_BYTES`), binary omitted with metadata (spec §2, §3.1).
- Weasel change is additive/read-only; does not alter the scan/check flow (spec §3.1).
- `Agents::Runner` `max_turns`: 8 → 30 (spec §3.2).
- `Llm::Client` `max_tokens`: 4096 → 16000 — the Opus 4.8 non-streaming report-length default per the claude-api reference (spec §3.2).
- Keep `thinking: {type: "adaptive"}` (already in `Llm::Client`) — do not change it.
- Log when a model turn returns `stop_reason == "max_tokens"` (spec §3.2, review finding #3).
- DRY, YAGNI, TDD, frequent commits.

---

### Task 1: Weasel — response body as searchable text (weasel repo)

**Files (weasel repo, branch `spike/weasel_mcp`):**
- Modify: `app/presenters/scan_export/surface_presenter.rb`
- Test: `spec/presenters/scan_export/surface_presenter_spec.rb`

**Interfaces:**
- `ScanExport::SurfacePresenter.new(request, redactor:).as_json` → surface record whose `text` is the redacted/capped **response** body (textual only) and whose `body` is the **response** body's `{ mime, bytes, sha256, omitted }`. `status`/`content_type` continue to come from the response.

- [ ] **Step 1: Write the failing presenter spec**

`spec/presenters/scan_export/surface_presenter_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScanExport::SurfacePresenter do
  let(:redactor) { Weasel::Export::Redactor.new(:max_body_bytes => 64_000) }
  let(:scan) { create(:scan) }
  let(:request) { create(:request, :scan => scan, :status => "crawled", :url => "http://t/a") }

  def present(response_body:, content_type:)
    response = create(:response, :request => request, :scan => scan, :status_code => 200,
                                 :headers => build(:headers, "Content-Type" => [content_type]))
    allow(response).to receive(:body).and_return(Weasel::Http::Body.new(response_body))
    allow(request).to receive(:response).and_return(response)
    described_class.new(request, :redactor => redactor).as_json
  end

  it "puts a textual response body into the searchable text field" do
    record = present(:response_body => "secret token in page", :content_type => "text/html")

    expect(record[:text]).to eq("secret token in page")
    expect(record[:body]).to include(:omitted => false, :mime => "text/html")
  end

  it "omits a binary response body but keeps metadata" do
    record = present(:response_body => "\x89PNG\r\n", :content_type => "image/png")

    expect(record[:text]).to be_nil
    expect(record[:body]).to include(:omitted => true)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/presenters/scan_export/surface_presenter_spec.rb`
Expected: FAIL — `text` is currently the request body (empty), so the first example's `expect(...).to eq("secret token in page")` fails.

- [ ] **Step 3: Change the presenter to use the response body**

In `app/presenters/scan_export/surface_presenter.rb`, replace `as_json` and drop the now-unused `request_mime`:

```ruby
    def as_json(*)
      response = @request.response
      body = @redactor.body(response&.body, :mime => content_type(response))
      {
        :type => "surface", :source => "weasel", :source_type => "Request",
        :source_id => @request.id.to_s, :source_revision => revision(response),
        :method => @request.method, :url => @request.url,
        :status => response&.status_code, :content_type => content_type(response),
        :text => body[:text], :body => body[:meta]
      }
    end

    private

    def revision(response)
      [@request.updated_at, response&.updated_at].compact.max.to_i
    end

    def content_type(response)
      Array(response&.headers&.to_h&.dig("Content-Type")).first
    end
```

(`@redactor.body` calls `text.to_s`, so a `Weasel::Http::Body` or `nil` both work; `nil`/binary → `text: nil`, `omitted: true`.)

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/presenters/scan_export/surface_presenter_spec.rb`
Expected: PASS.

- [ ] **Step 5: Confirm the existing export request spec still passes**

The existing `spec/requests/scan_export_spec.rb` creates responses with an empty body, so `text` is `nil` there — unchanged behavior.

Run: `bundle exec rspec spec/requests/scan_export_spec.rb spec/lib/weasel/export/redactor_spec.rb`
Expected: PASS.

- [ ] **Step 6: Rubocop + commit**

Run: `bundle exec rubocop --force-exclusion app/presenters/scan_export/surface_presenter.rb spec/presenters/scan_export/surface_presenter_spec.rb`
Expected: no offenses (fix any inline).

```bash
git add app/presenters/scan_export/surface_presenter.rb spec/presenters/scan_export/surface_presenter_spec.rb
git commit -m "[FIZZLE] export response body as searchable surface text"
```

---

### Task 2: Fizzle — raise agent turn budget (fizzle repo)

**Files (fizzle repo):**
- Modify: `app/services/agents/runner.rb`
- Test: `spec/services/agents/runner_spec.rb`

**Interfaces:**
- `Agents::Runner.new(llm:, tool_executor:, max_turns: 30)` — default raised from 8. Behavior otherwise unchanged.

- [ ] **Step 1: Write the failing test**

Append to `spec/services/agents/runner_spec.rb`:

```ruby
RSpec.describe Agents::Runner, "turn budget" do
  it "defaults to a 30-turn budget" do
    calls = 0
    llm = Object.new
    llm.define_singleton_method(:respond) do |system:, messages:, tools:|
      calls += 1
      Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)
        .new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
             tool_calls: [{ id: "c#{calls}", name: "noop", input: {} }])
    end
    executor = ->(name:, input:, id:) { "ok" }

    described_class.new(llm: llm, tool_executor: executor).run(system: "s", user_prompt: "u", tools: [])

    expect(calls).to eq(30)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/agents/runner_spec.rb -e "turn budget"`
Expected: FAIL — `calls` is 8 (the current default).

- [ ] **Step 3: Raise the default**

In `app/services/agents/runner.rb`, change the initializer default:

```ruby
    def initialize(llm:, tool_executor:, max_turns: 30)
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/agents/runner_spec.rb`
Expected: PASS (existing runner examples + the new one).

- [ ] **Step 5: Commit**

```bash
git add app/services/agents/runner.rb spec/services/agents/runner_spec.rb
git commit -m "feat(agents): raise agent turn budget 8 -> 30"
```

---

### Task 3: Fizzle — raise token budget + log truncation (fizzle repo)

**Files (fizzle repo):**
- Modify: `app/services/llm/client.rb`
- Test: `spec/services/llm/client_spec.rb`

**Interfaces:**
- `Llm::Client.new(anthropic:, model:, max_tokens: 16000)` — default raised from 4096. When a response's `stop_reason` is `"max_tokens"`, log a warning via `Rails.logger`.

- [ ] **Step 1: Write the failing tests**

Append to `spec/services/llm/client_spec.rb` (the `Block`/`Raw` structs and `anthropic`/`messages` doubles already exist at the top of the file):

```ruby
  it "sends the configured max_tokens (default 16000)" do
    raw = Raw.new(stop_reason: "end_turn", content: [Block.new(type: :text, text: "hi")])
    expect(messages).to receive(:create).with(hash_including(max_tokens: 16000)).and_return(raw)

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end

  it "logs a warning when a turn is truncated at max_tokens" do
    raw = Raw.new(stop_reason: "max_tokens", content: [Block.new(type: :text, text: "truncated")])
    allow(messages).to receive(:create).and_return(raw)
    expect(Rails.logger).to receive(:warn).with(/max_tokens/)

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/services/llm/client_spec.rb`
Expected: FAIL — `max_tokens` is 4096, and no truncation warning is logged.

- [ ] **Step 3: Raise max_tokens and log truncation**

In `app/services/llm/client.rb`, change the default and log on truncation:

```ruby
    def initialize(anthropic: Anthropic::Client.new, model: MODEL, max_tokens: 16_000)
```

In `#respond`, after building the `Response` and before returning it, add the truncation log. Replace:

```ruby
    def respond(system:, messages:, tools: [])
      raw = @anthropic.messages.create(**request(system, messages, tools))
      Response.new(
        text: text_from(raw), tool_calls: tool_calls_from(raw),
        assistant_message_param: { role: "assistant", content: raw.content },
        stop_reason: raw.stop_reason, thinking: thinking_from(raw)
      )
    end
```

with:

```ruby
    def respond(system:, messages:, tools: [])
      raw = @anthropic.messages.create(**request(system, messages, tools))
      if raw.stop_reason.to_s == "max_tokens"
        Rails.logger.warn("[fizzle] LLM turn truncated at max_tokens (#{@max_tokens}); output may be incomplete")
      end
      Response.new(
        text: text_from(raw), tool_calls: tool_calls_from(raw),
        assistant_message_param: { role: "assistant", content: raw.content },
        stop_reason: raw.stop_reason, thinking: thinking_from(raw)
      )
    end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/services/llm/client_spec.rb`
Expected: PASS.

- [ ] **Step 5: Run the full Fizzle suite**

Run: `bundle exec rspec`
Expected: PASS (all examples).

- [ ] **Step 6: Commit**

```bash
git add app/services/llm/client.rb spec/services/llm/client_spec.rb
git commit -m "feat(llm): raise max_tokens to 16000 and log max_tokens truncation"
```

---

## Self-review

**Spec coverage:** response body inline as searchable `text`, reusing the Redactor's textual/cap/omit policy (Task 1, spec §3.1); no Fizzle ingestion change needed (the record's `text` already flows through FTS); `max_turns` 8→30 (Task 2, spec §3.2); `max_tokens` 4096→16000 (Task 3, spec §3.2); `stop_reason == "max_tokens"` logged (Task 3, spec §3.2/§4); adaptive thinking untouched (Task 3 leaves `request` as-is).

**Placeholder scan:** none — every step has complete code and an exact command.

**Type consistency:** the presenter's `content_type(response)` is reused for both the record `content_type` and the redactor `mime`; `@redactor.body(response&.body, mime:)` matches `Weasel::Export::Redactor#body(text, mime:)` → `{ text:, meta: }`. `Agents::Runner.new(..., max_turns: 30)` keeps the same call sites (the conductor never passes `max_turns`). `Llm::Client.new(..., max_tokens: 16_000)` keeps the `respond` shape; `stop_reason` is already carried on `Llm::Response`.

**Expected outcome (spec §6):** with searchable content + budget, on evwa the recon agent can search/read response bodies and produce cited static findings; active testing (probe-confirmed IDOR) remains out of scope (deferred item #3).
