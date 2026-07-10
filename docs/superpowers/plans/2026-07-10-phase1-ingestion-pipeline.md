# Phase 1 — Ingestion Pipeline Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fill the engagement RAG from source data — the one-time Edgescan seed (⓪), continuous Weasel cursor import (①), and two-level reconciliation (②) — built and tested entirely against **faked source pages**, so it lands in the Fizzle repo without waiting on Plan 3.

**Architecture:** Deterministic, agent-free code (spec §7). A pure `Ingestion::RouteDeriver` canonicalizes URLs and derives route patterns; `Ingestion::Normalizer` turns one raw record into a canonical `surface` + exact `observation` via the store; `Ingestion::WeaselImporter` polls injected cursor pages, normalizes, commits the cursor per page (resumable/replay-safe), and emits a batch event; `Ingestion::EdgescanSeeder` runs once from an injected client. Sources (`pages`, `client`) and the Planner (`on_batch`) are injected ports.

**Tech Stack:** Ruby stdlib (`uri`), the Plan 1 `Rag::EngagementStore`, RSpec. No network, no Weasel, no MCP — all sources faked.

## Global Constraints

- Ingestion is code, not agents (spec §7). It owns seams ⓪–②, cursor transactions, normalization, reconciliation, and Planner events.
- Two-level surface model: canonical `surface` groups `(method, route_pattern, param_shape)`; exact `observation`s are never collapsed (spec seam ②). Edgescan/Weasel overlap lands on one surface with multiple observations.
- Reconciliation is **conservative**: scheme/host casing, default ports, fragments, path normalization, stable query ordering; a derived pattern is never treated as proof two observations are interchangeable (spec seam ②). Only numeric, UUID, and long-hex path segments are templated; slugs stay literal.
- Observation upsert is keyed by `(source, source_type, source_id)` and guarded by `source_revision`; a cursor is committed only after its page is committed, so retries/resumes are idempotent (spec seam ②). Replaying a page is safe.
- Historical Edgescan endpoints outside the authorized boundary are retained but marked `context_only` (spec seam ⓪).
- Each engagement has its own isolated store (Plan 1).
- DRY, YAGNI, TDD, frequent commits.

---

### Task 1: Cursor and seed state (store extension)

Adds the `ingestion_cursor` table (deferred from Plan 1) so import is resumable and the seed runs once.

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Produces on `Rag::EngagementStore`:
  - `#last_cursor(source)` → the committed cursor string, or `nil` if none.
  - `#commit_cursor(source, cursor)` → upserts the cursor for `source`.
  - `#seed_complete?(source)` → boolean.
  - `#mark_seed_complete(source)` → sets the seed flag for `source`.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "cursors and seed state" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  it "starts with no cursor and advances it" do
    expect(store.last_cursor("weasel")).to be_nil

    store.commit_cursor("weasel", "c1")
    store.commit_cursor("weasel", "c2")

    expect(store.last_cursor("weasel")).to eq("c2")
  end

  it "tracks seed completion per source" do
    expect(store.seed_complete?("edgescan")).to be(false)

    store.mark_seed_complete("edgescan")

    expect(store.seed_complete?("edgescan")).to be(true)
    expect(store.seed_complete?("weasel")).to be(false)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "cursors and seed state"`
Expected: FAIL — `undefined method 'last_cursor'`.

- [ ] **Step 3: Add schema and methods**

In `setup_schema`, add to the SQL batch:

```sql
CREATE TABLE IF NOT EXISTS ingestion_cursor (
  source        TEXT PRIMARY KEY,
  cursor        TEXT,
  seed_complete INTEGER NOT NULL DEFAULT 0,
  updated_at    TEXT
);
```

Add the methods (after `merge_observation_content`):

```ruby
def last_cursor(source)
  @db.get_first_value("SELECT cursor FROM ingestion_cursor WHERE source = ?", [source])
end

def commit_cursor(source, cursor)
  upsert_cursor_row(source) { |id| @db.execute("UPDATE ingestion_cursor SET cursor = ?, updated_at = ? WHERE source = ?", [cursor, now_iso, source]) }
end

def seed_complete?(source)
  @db.get_first_value("SELECT seed_complete FROM ingestion_cursor WHERE source = ?", [source]).to_i == 1
end

def mark_seed_complete(source)
  upsert_cursor_row(source) { @db.execute("UPDATE ingestion_cursor SET seed_complete = 1, updated_at = ? WHERE source = ?", [now_iso, source]) }
end
```

Add these private helpers (near `fts_quote`):

```ruby
def now_iso
  Time.now.utc.iso8601
end

def upsert_cursor_row(source)
  unless @db.get_first_value("SELECT 1 FROM ingestion_cursor WHERE source = ?", [source])
    @db.execute("INSERT INTO ingestion_cursor (source, updated_at) VALUES (?, ?)", [source, now_iso])
  end
  yield
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "cursors and seed state"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): ingestion cursor and seed-state store methods"
```

---

### Task 2: Route derivation and URL canonicalization

The most opinionated logic (spec §10). Pure functions, heavily tested.

**Files:**
- Create: `lib/ingestion/route_deriver.rb`
- Test: `spec/ingestion/route_deriver_spec.rb`

**Interfaces:**
- Produces: `Ingestion::RouteDeriver.derive(raw_url)` → `{ canonical_url:, route_pattern:, param_shape: }`.
  - `canonical_url`: scheme+host lowercased, default port dropped, fragment dropped, query params sorted by name, path preserved exactly.
  - `route_pattern`: `authority` + path with dynamic segments templated (`{id}`/`{uuid}`/`{hash}`); scheme excluded so `http`/`https` of one resource group together.
  - `param_shape`: `path:seg<i>:<type>,…;query:<sorted names>` (either part omitted when empty).

- [ ] **Step 1: Write the failing test**

`spec/ingestion/route_deriver_spec.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/route_deriver"

RSpec.describe Ingestion::RouteDeriver do
  def derive(url) = described_class.derive(url)

  it "templates a numeric id segment" do
    result = derive("http://ex.com/users/123")

    expect(result[:route_pattern]).to eq("ex.com/users/{id}")
    expect(result[:param_shape]).to eq("path:seg2:id")
    expect(result[:canonical_url]).to eq("http://ex.com/users/123")
  end

  it "templates a uuid segment" do
    result = derive("https://ex.com/orders/550e8400-e29b-41d4-a716-446655440000")

    expect(result[:route_pattern]).to eq("ex.com/orders/{uuid}")
  end

  it "leaves slugs literal (conservative)" do
    expect(derive("http://ex.com/blog/my-post")[:route_pattern]).to eq("ex.com/blog/my-post")
  end

  it "drops the default port, fragment, and lowercases host" do
    result = derive("http://EX.com:80/a#frag")

    expect(result[:canonical_url]).to eq("http://ex.com/a")
  end

  it "sorts query params in the canonical url and shape" do
    result = derive("http://ex.com/s?b=2&a=1")

    expect(result[:canonical_url]).to eq("http://ex.com/s?a=1&b=2")
    expect(result[:param_shape]).to eq("query:a,b")
  end

  it "groups http and https of the same resource under one route pattern" do
    a = derive("http://ex.com/users/1")[:route_pattern]
    b = derive("https://ex.com/users/2")[:route_pattern]

    expect(a).to eq(b)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/ingestion/route_deriver_spec.rb`
Expected: FAIL — `cannot load such file -- ingestion/route_deriver`.

- [ ] **Step 3: Write the deriver**

`lib/ingestion/route_deriver.rb`:

```ruby
# frozen_string_literal: true

require "uri"

module Ingestion
  # Conservative URL canonicalization + route-pattern derivation (spec seam ②,
  # §10). Only numeric, UUID, and long-hex path segments are templated; slugs
  # stay literal so two observations are never assumed interchangeable.
  module RouteDeriver
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    NUM  = /\A\d+\z/
    HEX  = /\A[0-9a-f]{16,}\z/i

    module_function

    def derive(raw_url)
      uri = URI.parse(raw_url)
      scheme = (uri.scheme || "http").downcase
      authority = authority_for(uri, scheme)
      path = uri.path.to_s.empty? ? "/" : uri.path

      pattern_segments = []
      param_types = []
      path.split("/", -1).each_with_index do |seg, i|
        type = param_type(seg)
        if type
          pattern_segments << "{#{type}}"
          param_types << "seg#{i}:#{type}"
        else
          pattern_segments << seg
        end
      end

      query_pairs = uri.query ? URI.decode_www_form(uri.query) : []
      query_names = query_pairs.map(&:first).uniq.sort
      sorted_query = query_pairs.sort_by(&:first)

      canonical = +"#{scheme}://#{authority}#{path}"
      canonical << "?#{URI.encode_www_form(sorted_query)}" unless sorted_query.empty?

      shape = []
      shape << "path:#{param_types.join(',')}" unless param_types.empty?
      shape << "query:#{query_names.join(',')}" unless query_names.empty?

      {
        canonical_url: canonical,
        route_pattern: "#{authority}#{pattern_segments.join('/')}",
        param_shape: shape.join(";")
      }
    end

    def authority_for(uri, scheme)
      host = (uri.host || "").downcase
      port = uri.port
      default = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
      default || port.nil? ? host : "#{host}:#{port}"
    end

    def param_type(seg)
      return "uuid" if seg.match?(UUID)
      return "id" if seg.match?(NUM)
      return "hash" if seg.match?(HEX)

      nil
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/ingestion/route_deriver_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/ingestion/route_deriver.rb spec/ingestion/route_deriver_spec.rb
git commit -m "feat(ingestion): conservative URL canonicalization + route derivation"
```

---

### Task 3: Scope policy + record normalizer

Turns one raw record into a canonical surface + exact observation, tagging scope. This is where reconciliation happens: overlapping Edgescan/Weasel records land on one surface, distinct observations.

**Files:**
- Create: `lib/ingestion/scope_policy.rb`
- Create: `lib/ingestion/normalizer.rb`
- Test: `spec/ingestion/normalizer_spec.rb`

**Interfaces:**
- Consumes: `Ingestion::RouteDeriver.derive`, `Rag::EngagementStore#upsert_surface`/`#upsert_observation`.
- Produces:
  - `Ingestion::ScopePolicy.new(prefixes:)` with `#in_scope?(canonical_url)` → boolean (true if the url starts with any prefix).
  - `Ingestion::Normalizer.normalize(store:, record:, scope_policy:)` → `{ surface_id:, observation_id:, scope_status: }`. `record` keys (symbol or string): `source, source_type, source_id, source_revision, method, url, status, content_type, text, observed_at`.

- [ ] **Step 1: Write the failing test**

`spec/ingestion/normalizer_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "ingestion/scope_policy"
require "ingestion/normalizer"

RSpec.describe Ingestion::Normalizer do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }

  def record(overrides = {})
    { source: "weasel", source_type: "Request", source_id: "req-1", source_revision: 1,
      method: "GET", url: "http://target.example/users/123", status: 200,
      content_type: "text/html", text: "hi", observed_at: "2026-07-10T00:00:00Z" }.merge(overrides)
  end

  it "creates a surface and an in-scope observation" do
    result = described_class.normalize(store: store, record: record, scope_policy: scope)

    expect(result[:scope_status]).to eq("in_scope")
    expect(store.get_observation(result[:observation_id])[:url]).to eq("http://target.example/users/123")
  end

  it "reconciles overlapping edgescan and weasel variants onto one surface" do
    described_class.normalize(store: store, record: record(source: "weasel", source_id: "req-1",
      url: "http://target.example/users/123"), scope_policy: scope)
    described_class.normalize(store: store, record: record(source: "edgescan", source_type: "Location",
      source_id: "loc-9", url: "http://target.example/users/456"), scope_policy: scope)

    expect(store.surface_count).to eq(1)
  end

  it "marks out-of-boundary history context_only" do
    result = described_class.normalize(store: store, record: record(source: "edgescan",
      source_id: "loc-x", url: "http://other.example/admin"), scope_policy: scope)

    expect(result[:scope_status]).to eq("context_only")
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/ingestion/normalizer_spec.rb`
Expected: FAIL — `cannot load such file -- ingestion/scope_policy`.

- [ ] **Step 3: Write scope policy and normalizer**

`lib/ingestion/scope_policy.rb`:

```ruby
# frozen_string_literal: true

module Ingestion
  # The customer-authorized testing boundary, from Weasel's scan config. A url
  # inside it is eligible for active testing; outside it is context-only.
  class ScopePolicy
    def initialize(prefixes:)
      @prefixes = Array(prefixes)
    end

    def in_scope?(canonical_url)
      @prefixes.any? { |prefix| canonical_url.start_with?(prefix) }
    end
  end
end
```

`lib/ingestion/normalizer.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/route_deriver"

module Ingestion
  # One raw source record -> a canonical surface + an exact observation
  # (spec seam ②). Reconciliation is implicit: records deriving the same
  # (method, route_pattern, param_shape) share a surface; their exact
  # observations stay separate, keyed by (source, source_type, source_id).
  module Normalizer
    module_function

    def normalize(store:, record:, scope_policy:)
      r = record.transform_keys(&:to_sym)
      derived = RouteDeriver.derive(r.fetch(:url))
      scope_status = scope_policy.in_scope?(derived[:canonical_url]) ? "in_scope" : "context_only"

      surface_id = store.upsert_surface(
        method: r.fetch(:method), route_pattern: derived[:route_pattern],
        param_shape: derived[:param_shape], scope_status: scope_status
      )
      observation_id = store.upsert_observation(
        source: r.fetch(:source), source_type: r.fetch(:source_type), source_id: r.fetch(:source_id),
        source_revision: r.fetch(:source_revision), surface_id: surface_id,
        url: derived[:canonical_url], method: r.fetch(:method), status: r[:status],
        content_type: r[:content_type], text: r[:text], observed_at: r[:observed_at]
      )
      { surface_id: surface_id, observation_id: observation_id, scope_status: scope_status }
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/ingestion/normalizer_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/ingestion/scope_policy.rb lib/ingestion/normalizer.rb spec/ingestion/normalizer_spec.rb
git commit -m "feat(ingestion): scope policy + record normalizer with implicit reconciliation"
```

---

### Task 4: Weasel importer (cursor polling, resumable, replay-safe)

Polls injected cursor pages from the last committed cursor, normalizes each record, commits the cursor per page, and emits a batch event.

**Files:**
- Create: `lib/ingestion/weasel_importer.rb`
- Test: `spec/ingestion/weasel_importer_spec.rb`

**Interfaces:**
- Consumes: `Ingestion::Normalizer`, `Rag::EngagementStore#last_cursor`/`#commit_cursor`.
- Produces:
  - `Ingestion::WeaselImporter.new(store:, pages:, scope_policy:, on_batch: nil)`. `pages` responds to `fetch(cursor:, limit:)` → `{ records: [...], next_cursor: <string> }`; a page whose `next_cursor` equals the requested `cursor` means "caught up".
  - `#import_available(limit: 100)` → integer count of pages processed. Drains until caught up. `on_batch` (if given) is called `{ count:, cursor: }` per committed page.

- [ ] **Step 1: Write the failing test**

`spec/ingestion/weasel_importer_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "ingestion/scope_policy"
require "ingestion/weasel_importer"

RSpec.describe Ingestion::WeaselImporter do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }

  # A scripted page source keyed by the incoming cursor.
  class FakePages
    def initialize(script) = @script = script
    def fetch(cursor:, limit:) = @script.fetch(cursor)
  end

  def rec(id, url)
    { source: "weasel", source_type: "Request", source_id: id, source_revision: 1,
      method: "GET", url: url }
  end

  it "imports two pages and advances the cursor" do
    pages = FakePages.new(
      nil  => { records: [rec("r1", "http://target.example/a")], next_cursor: "c1" },
      "c1" => { records: [rec("r2", "http://target.example/b")], next_cursor: "c2" },
      "c2" => { records: [], next_cursor: "c2" }
    )
    batches = []
    importer = described_class.new(store: store, pages: pages, scope_policy: scope,
                                   on_batch: ->(count:, cursor:) { batches << [count, cursor] })

    processed = importer.import_available

    expect(processed).to eq(3)
    expect(store.last_cursor("weasel")).to eq("c2")
    expect(batches).to eq([[1, "c1"], [1, "c2"], [0, "c2"]])
  end

  it "is replay-safe: re-importing the same pages adds no duplicate observations" do
    pages = FakePages.new(
      nil  => { records: [rec("r1", "http://target.example/a")], next_cursor: "c1" },
      "c1" => { records: [], next_cursor: "c1" }
    )
    described_class.new(store: store, pages: pages, scope_policy: scope).import_available
    store.commit_cursor("weasel", nil) # rewind as if a resume re-reads from the start
    described_class.new(store: store, pages: pages, scope_policy: scope).import_available

    expect(store.search("", source: "weasel")).to eq([]) # sanity: search needs a query
    expect(store.get_observation(1)[:source_id]).to eq("r1")
    expect(store.instance_variable_get(:@db).get_first_value("SELECT COUNT(*) FROM observation")).to eq(1)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/ingestion/weasel_importer_spec.rb`
Expected: FAIL — `cannot load such file -- ingestion/weasel_importer`.

- [ ] **Step 3: Write the importer**

`lib/ingestion/weasel_importer.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/normalizer"

module Ingestion
  # Continuous cursor import (spec seam ①). Polls from the last committed cursor,
  # normalizes each record, and commits the cursor only after the page's records
  # are committed, so retries and resumes are idempotent. `pages` is injected, so
  # the same importer runs against Weasel's REST feed or faked pages.
  class WeaselImporter
    SOURCE = "weasel"

    def initialize(store:, pages:, scope_policy:, on_batch: nil)
      @store = store
      @pages = pages
      @scope = scope_policy
      @on_batch = on_batch
    end

    def import_available(limit: 100)
      processed = 0
      loop do
        cursor = @store.last_cursor(SOURCE)
        page = @pages.fetch(cursor: cursor, limit: limit).transform_keys(&:to_sym)
        records = page[:records] || []
        records.each { |r| Normalizer.normalize(store: @store, record: r, scope_policy: @scope) }
        next_cursor = page[:next_cursor]
        @store.commit_cursor(SOURCE, next_cursor)
        @on_batch&.call(count: records.size, cursor: next_cursor)
        processed += 1
        break if next_cursor == cursor
      end
      processed
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/ingestion/weasel_importer_spec.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/ingestion/weasel_importer.rb spec/ingestion/weasel_importer_spec.rb
git commit -m "feat(ingestion): resumable, replay-safe Weasel cursor importer"
```

---

### Task 5: Edgescan seeder (one-time)

Runs once at engagement start from an injected client: normalizes the durable sitemap (context-only outside scope) and imports prior findings.

**Files:**
- Create: `lib/ingestion/edgescan_seeder.rb`
- Test: `spec/ingestion/edgescan_seeder_spec.rb`

**Interfaces:**
- Consumes: `Ingestion::Normalizer`, `Rag::EngagementStore#seed_complete?`/`#mark_seed_complete`/`#import_source_finding`.
- Produces:
  - `Ingestion::EdgescanSeeder.new(store:, client:, scope_policy:, on_batch: nil)`. `client` responds to `sitemap` → array of surface records (each will carry `source: "edgescan"`) and `findings` → array of `{ source_type:, source_id:, definition:, state: }`.
  - `#seed` → `:seeded` on first run, `:already_seeded` if the seed was already completed.

- [ ] **Step 1: Write the failing test**

`spec/ingestion/edgescan_seeder_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"
require "ingestion/scope_policy"
require "ingestion/edgescan_seeder"

RSpec.describe Ingestion::EdgescanSeeder do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }

  let(:client) do
    double(
      sitemap: [
        { source: "edgescan", source_type: "Location", source_id: "loc-1", source_revision: 1,
          method: "GET", url: "http://target.example/dashboard" },
        { source: "edgescan", source_type: "Location", source_id: "loc-2", source_revision: 1,
          method: "GET", url: "http://legacy.example/old" }
      ],
      findings: [{ source_type: "Vulnerability", source_id: "ev-1", definition: "xss", state: "open" }]
    )
  end

  it "seeds sitemap and findings once, marking out-of-scope history context_only" do
    expect(described_class.new(store: store, client: client, scope_policy: scope).seed).to eq(:seeded)

    expect(store.surface_count).to eq(2)
    expect(store.source_finding_count).to eq(1)
    context_only = store.instance_variable_get(:@db)
      .get_first_value("SELECT scope_status FROM surface WHERE route_pattern = 'legacy.example/old'")
    expect(context_only).to eq("context_only")
  end

  it "does not seed twice" do
    described_class.new(store: store, client: client, scope_policy: scope).seed

    expect(described_class.new(store: store, client: client, scope_policy: scope).seed).to eq(:already_seeded)
    expect(store.source_finding_count).to eq(1)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/ingestion/edgescan_seeder_spec.rb`
Expected: FAIL — `cannot load such file -- ingestion/edgescan_seeder`.

- [ ] **Step 3: Write the seeder**

`lib/ingestion/edgescan_seeder.rb`:

```ruby
# frozen_string_literal: true

require "ingestion/normalizer"

module Ingestion
  # One-time Edgescan seed (spec seam ⓪). Read-only, code-driven, runs once per
  # engagement. Durable sitemap becomes surfaces/observations (context-only when
  # outside the authorized boundary); prior findings become source_findings.
  class EdgescanSeeder
    SOURCE = "edgescan"

    def initialize(store:, client:, scope_policy:, on_batch: nil)
      @store = store
      @client = client
      @scope = scope_policy
      @on_batch = on_batch
    end

    def seed
      return :already_seeded if @store.seed_complete?(SOURCE)

      records = @client.sitemap
      records.each { |r| Normalizer.normalize(store: @store, record: r, scope_policy: @scope) }
      @client.findings.each do |f|
        f = f.transform_keys(&:to_sym)
        @store.import_source_finding(
          source: SOURCE, source_type: f.fetch(:source_type), source_id: f.fetch(:source_id),
          definition: f[:definition], state: f[:state]
        )
      end
      @store.mark_seed_complete(SOURCE)
      @on_batch&.call(count: records.size, cursor: nil)
      :seeded
    end
  end
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/ingestion/edgescan_seeder_spec.rb`
Expected: PASS.

- [ ] **Step 5: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS (all Plan 1, 2, 4 examples green).

- [ ] **Step 6: Commit**

```bash
git add lib/ingestion/edgescan_seeder.rb spec/ingestion/edgescan_seeder_spec.rb
git commit -m "feat(ingestion): one-time Edgescan seeder with context-only history"
```

---

## Self-review

**Spec coverage:** seam ⓪ Edgescan seed once + context-only history (Task 5); seam ① continuous cursor import, resumable/replay-safe (Task 4); seam ② two-level surface model + conservative reconciliation + revision-guarded upsert + cursor-after-page commit (Tasks 2/3/4); Planner-triage events via `on_batch` (Tasks 4/5). `ingestion_cursor` table (Task 1).

**Deferred:** `task_fingerprint` and the Planner's enqueue/reprioritize/cancel logic (spec seam ②, §6) belong to the Planner component, not ingestion — ingestion only *emits* the batch event here. The real Weasel `pages` source and Edgescan `client` (the `edge-cli` MCP wrapper) replace the fakes in Plan 3 / the Weasel-client wiring; the injected ports are unchanged.

**Placeholder scan:** none — every step has complete code and an exact command.

**Type consistency:** `RouteDeriver.derive` returns `canonical_url`/`route_pattern`/`param_shape`, consumed by `Normalizer` (Task 3). `Normalizer.normalize(store:, record:, scope_policy:)` is called identically by `WeaselImporter` (Task 4) and `EdgescanSeeder` (Task 5). `pages.fetch(cursor:, limit:)` → `{records:, next_cursor:}` and the "next_cursor == cursor means caught up" convention are consistent between the importer and its test. Store methods `last_cursor`/`commit_cursor`/`seed_complete?`/`mark_seed_complete` (Task 1) match their callers.
