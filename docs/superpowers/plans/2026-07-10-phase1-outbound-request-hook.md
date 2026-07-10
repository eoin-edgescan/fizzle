# Phase 1 — Outbound-Request Hook + Evidence Capture Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enforce Weasel's authorized boundary on every agent HTTP request before it is sent, and capture every allowed request/response as a citable `agent_http` observation (spec §4 "Agent HTTP requests", §7, §8).

**Architecture:** Two hooks around an injected executor, mirroring legwork's `ScopeGuard` (pre) / `PersistAndRedact` (post). `Hooks::OutboundGuard` is a pure, **fail-closed** pre-hook that checks scope (reusing Plan 4's canonicalization + `ScopePolicy`), allowed methods, and throttle. `Hooks::EvidenceCapture` is the post-hook that redacts and persists the traffic via Plan 4's `Normalizer` as an `agent_http` observation. `Http::Requester` wires guard → executor → capture; a blocked request never reaches the executor. The executor is injected, so no real target traffic is sent in tests.

**Tech Stack:** Ruby stdlib (`uri`), Plan 1 `Rag::EngagementStore`, Plan 4 `Ingestion::RouteDeriver` / `ScopePolicy` / `Normalizer`, RSpec.

## Global Constraints

- The hook is the enforcement boundary for agent HTTP (spec §7). It reads the latest imported Weasel policy: authorized host/path scope, allowed methods, throttle.
- Requests outside the boundary — including context-only Edgescan locations — are blocked **before transmission** (spec §4). A blocked request never calls the executor.
- Scope decisions use the **same canonicalization as ingestion** (`RouteDeriver`), so an allowed request maps to the surface it will be stored under.
- The guard **fails closed**: an unparseable/nil url is refused, never crash the caller (legwork `ScopeGuard` principle).
- Phase 1 supplies **no authentication material** for agent requests (spec §4, §9).
- Allowed traffic is captured automatically as an `agent_http` observation, applying the same redaction + body-size policy contract as the Weasel export, linked to its canonical surface and citable (spec §4).
- DRY, YAGNI, TDD, frequent commits.

---

### Task 1: Throttle

Deterministic per-host request spacing honoring Weasel's throttle. Injected clock; no real sleeping in the computation.

**Files:**
- Create: `lib/http/throttle.rb`
- Test: `spec/http/throttle_spec.rb`

**Interfaces:**
- Produces: `Http::Throttle.new(min_interval_seconds:)` with `#delay_for(host, now:)` → Float seconds the caller must wait (0.0 if enough time elapsed). It records the effective send time per host, so back-to-back calls queue at `min_interval` spacing; distinct hosts are independent.

- [ ] **Step 1: Write the failing test**

`spec/http/throttle_spec.rb`:

```ruby
# frozen_string_literal: true

require "http/throttle"

RSpec.describe Http::Throttle do
  subject(:throttle) { described_class.new(min_interval_seconds: 2.0) }

  it "does not delay the first request to a host" do
    expect(throttle.delay_for("a.example", now: 100.0)).to eq(0.0)
  end

  it "spaces successive requests to the same host by the interval" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("a.example", now: 100.0)).to eq(2.0)
    expect(throttle.delay_for("a.example", now: 100.0)).to eq(4.0)
  end

  it "throttles hosts independently" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("b.example", now: 100.0)).to eq(0.0)
  end

  it "does not delay once enough time has elapsed" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("a.example", now: 103.0)).to eq(0.0)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/http/throttle_spec.rb`
Expected: FAIL — `cannot load such file -- http/throttle`.

- [ ] **Step 3: Write the throttle**

`lib/http/throttle.rb`:

```ruby
# frozen_string_literal: true

module Http
  # Per-host request spacing honoring Weasel's throttle (spec §4). Pure and
  # deterministic: the caller passes `now`, and delay_for records the effective
  # send time so successive requests to one host queue at min_interval spacing.
  class Throttle
    def initialize(min_interval_seconds:)
      @min_interval = min_interval_seconds.to_f
      @next_free = {}
    end

    def delay_for(host, now:)
      earliest = @next_free[host] ? [now, @next_free[host]].max : now
      delay = earliest - now
      @next_free[host] = earliest + @min_interval
      delay
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/http/throttle_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/http/throttle.rb spec/http/throttle_spec.rb
git commit -m "feat(http): deterministic per-host throttle"
```

---

### Task 2: Redaction policy

Strips sensitive headers and caps body size — the capture-side of the redaction contract.

**Files:**
- Create: `lib/http/redaction_policy.rb`
- Test: `spec/http/redaction_policy_spec.rb`

**Interfaces:**
- Produces: `Http::RedactionPolicy.new(max_body_bytes:, sensitive_headers: DEFAULT_SENSITIVE)`.
  - `#redact_headers(headers)` → a new hash with sensitive header values (case-insensitive match) replaced by `"[REDACTED]"`.
  - `#cap_body(body)` → `{ text:, truncated:, original_bytes: }`; `text` is the UTF-8-safe first `max_body_bytes` bytes.
  - `DEFAULT_SENSITIVE` = `%w[authorization cookie set-cookie proxy-authorization]`.

- [ ] **Step 1: Write the failing test**

`spec/http/redaction_policy_spec.rb`:

```ruby
# frozen_string_literal: true

require "http/redaction_policy"

RSpec.describe Http::RedactionPolicy do
  subject(:policy) { described_class.new(max_body_bytes: 8) }

  it "redacts sensitive headers case-insensitively" do
    result = policy.redact_headers("Authorization" => "Bearer x", "Accept" => "text/html", "cookie" => "sid=1")

    expect(result).to eq("Authorization" => "[REDACTED]", "Accept" => "text/html", "cookie" => "[REDACTED]")
  end

  it "caps an oversized body and flags truncation" do
    result = policy.cap_body("0123456789")

    expect(result[:text]).to eq("01234567")
    expect(result[:truncated]).to be(true)
    expect(result[:original_bytes]).to eq(10)
  end

  it "leaves a small body intact" do
    result = policy.cap_body("hi")

    expect(result).to eq(text: "hi", truncated: false, original_bytes: 2)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/http/redaction_policy_spec.rb`
Expected: FAIL — `cannot load such file -- http/redaction_policy`.

- [ ] **Step 3: Write the policy**

`lib/http/redaction_policy.rb`:

```ruby
# frozen_string_literal: true

module Http
  # The capture-side redaction contract (spec §4): the same header allowlist and
  # body-size policy the Weasel export applies, so agent-captured traffic never
  # leaks secrets and never bloats the RAG.
  class RedactionPolicy
    DEFAULT_SENSITIVE = %w[authorization cookie set-cookie proxy-authorization].freeze

    def initialize(max_body_bytes:, sensitive_headers: DEFAULT_SENSITIVE)
      @max_body_bytes = max_body_bytes
      @sensitive = sensitive_headers.map(&:downcase)
    end

    def redact_headers(headers)
      headers.to_h.each_with_object({}) do |(name, value), out|
        out[name] = @sensitive.include?(name.to_s.downcase) ? "[REDACTED]" : value
      end
    end

    def cap_body(body)
      text = body.to_s
      bytes = text.bytesize
      return { text: text, truncated: false, original_bytes: bytes } if bytes <= @max_body_bytes

      { text: text.byteslice(0, @max_body_bytes).scrub, truncated: true, original_bytes: bytes }
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/http/redaction_policy_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/http/redaction_policy.rb spec/http/redaction_policy_spec.rb
git commit -m "feat(http): redaction policy for sensitive headers and body caps"
```

---

### Task 3: Outbound guard (pre-hook)

The fail-closed enforcement boundary: scope + method + throttle.

**Files:**
- Create: `lib/hooks/outbound_guard.rb`
- Test: `spec/hooks/outbound_guard_spec.rb`

**Interfaces:**
- Consumes: `Ingestion::RouteDeriver`, `Ingestion::ScopePolicy`, `Http::Throttle`.
- Produces: `Hooks::OutboundGuard.new(scope_policy:, allowed_methods:, throttle: nil, sleeper: ->(s) { sleep s }, clock: -> { Time.now.to_f })`.
  - `#check(method:, url:)` → `{ allowed:, reason:, detail:, waited: }`. `reason` is `nil` when allowed, else `"method_not_allowed"`, `"out_of_scope"`, or `"unparseable"`. When allowed and a throttle is set, it applies the delay via `sleeper` and reports `waited`. Fails closed on any parse error.

- [ ] **Step 1: Write the failing test**

`spec/hooks/outbound_guard_spec.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/scope_policy"
require "http/throttle"
require "hooks/outbound_guard"

RSpec.describe Hooks::OutboundGuard do
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }

  def guard(**overrides)
    described_class.new(scope_policy: scope, allowed_methods: %w[GET POST], **overrides)
  end

  it "allows an in-scope request with an allowed method" do
    expect(guard.check(method: "GET", url: "http://target.example/users/1")).to include(allowed: true, reason: nil)
  end

  it "blocks an out-of-scope host before sending" do
    result = guard.check(method: "GET", url: "http://other.example/admin")

    expect(result).to include(allowed: false, reason: "out_of_scope")
  end

  it "blocks a disallowed method" do
    result = guard.check(method: "DELETE", url: "http://target.example/users/1")

    expect(result).to include(allowed: false, reason: "method_not_allowed")
  end

  it "fails closed on an unparseable url" do
    result = guard.check(method: "GET", url: nil)

    expect(result).to include(allowed: false, reason: "unparseable")
  end

  it "applies throttle delay via the injected sleeper when allowed" do
    slept = []
    g = guard(throttle: Http::Throttle.new(min_interval_seconds: 2.0),
              sleeper: ->(s) { slept << s }, clock: -> { 100.0 })

    g.check(method: "GET", url: "http://target.example/a")
    g.check(method: "GET", url: "http://target.example/b")

    expect(slept).to eq([2.0])
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/hooks/outbound_guard_spec.rb`
Expected: FAIL — `cannot load such file -- hooks/outbound_guard`.

- [ ] **Step 3: Write the guard**

`lib/hooks/outbound_guard.rb`:

```ruby
# frozen_string_literal: true

require "uri"
require "ingestion/route_deriver"

module Hooks
  # Pre-hook (spec §4, §7): the enforcement boundary for agent HTTP. Refuses any
  # request outside Weasel's authorized scope or allowed methods, and applies
  # throttle, before the request is sent. Pure decision + throttle side effect;
  # fails closed on anything it cannot parse.
  class OutboundGuard
    def initialize(scope_policy:, allowed_methods:, throttle: nil,
                   sleeper: ->(s) { sleep s }, clock: -> { Time.now.to_f })
      @scope = scope_policy
      @allowed_methods = allowed_methods.map(&:upcase)
      @throttle = throttle
      @sleeper = sleeper
      @clock = clock
    end

    def check(method:, url:)
      canonical = Ingestion::RouteDeriver.derive(url)[:canonical_url]
      host = URI.parse(canonical).host
      raise URI::InvalidURIError if host.nil?

      unless @allowed_methods.include?(method.to_s.upcase)
        return decision(false, "method_not_allowed", "method #{method} not allowed")
      end
      unless @scope.in_scope?(canonical)
        return decision(false, "out_of_scope", "REFUSED out-of-scope #{canonical}")
      end

      waited = 0.0
      if @throttle
        waited = @throttle.delay_for(host, now: @clock.call)
        @sleeper.call(waited) if waited.positive?
      end
      decision(true, nil, "allowed #{canonical}", waited: waited)
    rescue URI::InvalidURIError, TypeError
      decision(false, "unparseable", "REFUSED unparseable url #{url.inspect}")
    end

    private

    def decision(allowed, reason, detail, waited: 0.0)
      { allowed: allowed, reason: reason, detail: "outbound_guard: #{detail}", waited: waited }
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/hooks/outbound_guard_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/hooks/outbound_guard.rb spec/hooks/outbound_guard_spec.rb
git commit -m "feat(hooks): fail-closed outbound guard (scope + method + throttle)"
```

---

### Task 4: Evidence capture (post-hook)

Redacts and persists allowed traffic as a citable `agent_http` observation.

**Files:**
- Create: `lib/hooks/evidence_capture.rb`
- Test: `spec/hooks/evidence_capture_spec.rb`

**Interfaces:**
- Consumes: `Ingestion::Normalizer`, `Http::RedactionPolicy`, `Rag::EngagementStore`.
- Produces: `Hooks::EvidenceCapture.new(store:, scope_policy:, redaction:)`.
  - `#capture(source_id:, request:, response:, observed_at: nil)` → `{ observation_id:, redacted_headers:, body:, truncated: }`. `request` = `{ method:, url:, headers: }`; `response` = `{ status:, content_type:, body:, headers: }`. Persists an `agent_http` / `AgentRequest` observation whose text is the capped body; returns the redacted response for the harness to hand back to the agent.

- [ ] **Step 1: Write the failing test**

`spec/hooks/evidence_capture_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "ingestion/scope_policy"
require "http/redaction_policy"
require "hooks/evidence_capture"

RSpec.describe Hooks::EvidenceCapture do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }
  let(:capture) do
    described_class.new(store: store, scope_policy: scope,
                        redaction: Http::RedactionPolicy.new(max_body_bytes: 8))
  end

  it "persists an agent_http observation and returns the redacted response" do
    result = capture.capture(
      source_id: "areq-1",
      request: { method: "GET", url: "http://target.example/orders/9", headers: { "Cookie" => "sid=1" } },
      response: { status: 200, content_type: "application/json", body: "0123456789", headers: { "Set-Cookie" => "x" } }
    )

    obs = store.get_observation(result[:observation_id])
    expect(obs).to include(source: "agent_http", url: "http://target.example/orders/9", status: 200)
    expect(obs[:text]).to eq("01234567")
    expect(result[:truncated]).to be(true)
    expect(result[:redacted_headers]).to eq("Set-Cookie" => "[REDACTED]")
  end

  it "makes captured evidence searchable and citable" do
    id = capture.capture(
      source_id: "areq-2",
      request: { method: "GET", url: "http://target.example/x", headers: {} },
      response: { status: 200, content_type: "text/html", body: "idortoken", headers: {} }
    )[:observation_id]

    expect(store.search("idortoken", source: "agent_http").map { |r| r[:id] }).to include(id)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/hooks/evidence_capture_spec.rb`
Expected: FAIL — `cannot load such file -- hooks/evidence_capture`.

- [ ] **Step 3: Write the capture hook**

`lib/hooks/evidence_capture.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/normalizer"

module Hooks
  # Post-hook (spec §4): every allowed agent request/response is captured as an
  # agent_http observation. The body is capped and stored (citable evidence); the
  # response returned to the agent has sensitive headers redacted.
  class EvidenceCapture
    def initialize(store:, scope_policy:, redaction:)
      @store = store
      @scope = scope_policy
      @redaction = redaction
    end

    def capture(source_id:, request:, response:, observed_at: nil)
      capped = @redaction.cap_body(response[:body])
      result = Ingestion::Normalizer.normalize(
        store: @store, scope_policy: @scope,
        record: {
          source: "agent_http", source_type: "AgentRequest", source_id: source_id, source_revision: 1,
          method: request[:method], url: request[:url], status: response[:status],
          content_type: response[:content_type], text: capped[:text], observed_at: observed_at
        }
      )
      {
        observation_id: result[:observation_id],
        redacted_headers: @redaction.redact_headers(response[:headers] || {}),
        body: capped[:text],
        truncated: capped[:truncated]
      }
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/hooks/evidence_capture_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/hooks/evidence_capture.rb spec/hooks/evidence_capture_spec.rb
git commit -m "feat(hooks): capture allowed agent traffic as agent_http observations"
```

---

### Task 5: Requester (guard → executor → capture)

Ties the hooks around an injected executor. A blocked request never reaches the executor — no target traffic.

**Files:**
- Create: `lib/http/requester.rb`
- Test: `spec/http/requester_spec.rb`

**Interfaces:**
- Consumes: `Hooks::OutboundGuard`, `Hooks::EvidenceCapture`, an injected `executor`.
- Produces: `Http::Requester.new(guard:, capture:, executor:)`. `executor` responds to `call(method:, url:, headers:)` → `{ status:, headers:, body:, content_type: }`.
  - `#request(method:, url:, source_id:, headers: {})` → on block: `{ blocked: true, reason: }` (executor NOT called); on allow: `{ blocked: false, status:, observation_id:, body:, truncated: }`.

- [ ] **Step 1: Write the failing test**

`spec/http/requester_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "ingestion/scope_policy"
require "http/redaction_policy"
require "hooks/outbound_guard"
require "hooks/evidence_capture"
require "http/requester"

RSpec.describe Http::Requester do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }
  let(:guard) { Hooks::OutboundGuard.new(scope_policy: scope, allowed_methods: %w[GET]) }
  let(:capture) do
    Hooks::EvidenceCapture.new(store: store, scope_policy: scope,
                               redaction: Http::RedactionPolicy.new(max_body_bytes: 1024))
  end

  # An executor that records whether it ran, so we can prove blocks never send.
  class SpyExecutor
    attr_reader :calls
    def initialize(response) = (@response = response; @calls = 0)
    def call(method:, url:, headers:) = (@calls += 1; @response)
  end

  it "sends an allowed request and returns the captured observation" do
    executor = SpyExecutor.new(status: 200, headers: {}, body: "ok", content_type: "text/plain")
    result = described_class.new(guard: guard, capture: capture, executor: executor)
             .request(method: "GET", url: "http://target.example/a", source_id: "areq-1")

    expect(result).to include(blocked: false, status: 200)
    expect(store.get_observation(result[:observation_id])[:source]).to eq("agent_http")
    expect(executor.calls).to eq(1)
  end

  it "blocks an out-of-scope request without calling the executor" do
    executor = SpyExecutor.new(status: 200, headers: {}, body: "ok", content_type: "text/plain")
    result = described_class.new(guard: guard, capture: capture, executor: executor)
             .request(method: "GET", url: "http://other.example/a", source_id: "areq-2")

    expect(result).to include(blocked: true, reason: "out_of_scope")
    expect(executor.calls).to eq(0)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/http/requester_spec.rb`
Expected: FAIL — `cannot load such file -- http/requester`.

- [ ] **Step 3: Write the requester**

`lib/http/requester.rb`:

```ruby
# frozen_string_literal: true

module Http
  # Ties the outbound hooks around an injected executor (spec §4). The guard runs
  # first; a blocked request never reaches the executor, so nothing is sent. An
  # allowed request is executed, then captured as evidence before returning.
  class Requester
    def initialize(guard:, capture:, executor:)
      @guard = guard
      @capture = capture
      @executor = executor
    end

    def request(method:, url:, source_id:, headers: {})
      decision = @guard.check(method: method, url: url)
      return { blocked: true, reason: decision[:reason] } unless decision[:allowed]

      response = @executor.call(method: method, url: url, headers: headers)
      captured = @capture.capture(
        source_id: source_id,
        request: { method: method, url: url, headers: headers },
        response: response
      )
      {
        blocked: false, status: response[:status],
        observation_id: captured[:observation_id],
        body: captured[:body], truncated: captured[:truncated]
      }
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/http/requester_spec.rb`
Expected: PASS.

- [ ] **Step 5: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS (all Plan 1, 2, 4, 5 examples green).

- [ ] **Step 6: Commit**

```bash
git add lib/http/requester.rb spec/http/requester_spec.rb
git commit -m "feat(http): requester wiring guard, executor, and evidence capture"
```

---

## Self-review

**Spec coverage (§4 agent HTTP):** host/path scope enforced before send (Task 3); allowed-method enforcement (Task 3); throttle compliance (Tasks 1/3); context-only/out-of-scope blocked before transmission (Task 3, via `ScopePolicy` prefixes = authorized boundary); no auth material supplied (nothing injects credentials — Phase 1); automatic capture as `agent_http` observation with redaction + body cap, searchable/citable (Tasks 2/4); blocked requests never sent (Task 5, spy executor asserts zero calls). Fail-closed on unparseable urls (Task 3, legwork `ScopeGuard` principle).

**Placeholder scan:** none — every step has complete code and an exact command.

**Type consistency:** `OutboundGuard#check` returns `{ allowed:, reason:, detail:, waited: }`, consumed by `Requester` (Task 5). `EvidenceCapture#capture(source_id:, request:, response:)` returns `{ observation_id:, redacted_headers:, body:, truncated: }`, consumed by `Requester`. `Throttle#delay_for(host, now:)` matches its call in `OutboundGuard`. `RedactionPolicy#cap_body` returns `{ text:, truncated:, original_bytes: }`, consumed by `EvidenceCapture`. Executor contract `call(method:, url:, headers:)` → `{ status:, headers:, body:, content_type: }` is consistent across `Requester` and its test.

**Deferred / carried forward:** the real curl executor (a concrete object implementing `call(method:, url:, headers:)`) and the Claude-Code-level PreToolUse wiring replace the injected/spy executor when the agent harness lands. The `max_body_bytes`, `allowed_methods`, throttle interval, and scope prefixes are sourced from the imported Weasel scan config (Plan 4's config stream) at engagement start rather than hardcoded.
