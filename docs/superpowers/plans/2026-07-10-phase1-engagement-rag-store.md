# Phase 1 — Engagement RAG Store Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the per-engagement SQLite + FTS5 knowledge store (spec §5) — the isolated data foundation every Phase 1 seam reads and writes through.

**Architecture:** A standalone `Rag::EngagementStore` Ruby class wrapping one SQLite database per engagement, mirroring legwork's `Rag::Store` pattern (raw SQLite3, not ActiveRecord, so the store stays a distinct thing the MCP server will later own). It implements the spec's two-level surface model (canonical `surface` ← exact `observation`), agent `rag_record`s, an explicit `citation` edge, imported `source_finding`s, and `finding_link`s. FTS5 indexes safe text; structured columns support exact filters.

**Tech Stack:** Ruby, `sqlite3` gem (FTS5-enabled), RSpec. No Rails and no network dependency — the store is pure Ruby and fully testable in-memory (`:memory:`).

## Global Constraints

- One isolated SQLite database **per engagement**; source data from different engagements is never colocated (spec §2, §5).
- Provenance is **explicit relational links**, never embedded provenance JSON (spec §2 seam ②).
- A source observation is upserted by `(source, source_type, source_id)` and **guarded by its source revision** — an incoming revision less than or equal to the stored one is a no-op (spec seam ②).
- The two-level surface model: a **canonical surface** groups `(method, route_pattern, param_shape)`; **observations** retain every exact variant and are never collapsed (spec seam ②).
- `source` ∈ {`edgescan`, `weasel`, `agent_http`}; `rag_record.kind` ∈ {`hypothesis`, `reasoning`, `finding`, `summary`} (spec §5).
- Store is raw SQLite3, not ActiveRecord, and must run in-memory for tests (legwork `Rag::Store` pattern).
- DRY, YAGNI, TDD, frequent commits.

---

## Phase 1 plan roadmap (this plan is Plan 1 of 5)

Phase 1 of the integration spec decomposes into five independently-testable plans, built bottom-up:

1. **Engagement RAG store** — *this plan*. The per-engagement SQLite+FTS5 schema and store operations. No external deps.
2. **RAG MCP server** — `rag_search`/`rag_get`/`rag_write` + live-hydration tool over the store; the only agent-facing interface. Depends on 1.
3. **Weasel cursor export (weasel repo)** — the versioned `GET /api/scans/:scan_id/export` endpoint + redaction. Independent; testable in the weasel repo.
4. **Ingestion pipeline** — Edgescan seed (⓪), Weasel cursor polling (①), reconciliation (②), cursor commits. Depends on 1; tested against faked source pages, so it does not block on 3.
5. **Outbound-request hook + capture** — policy-checked `curl`, evidence capture as `agent_http` observations. Depends on 1 and on imported scan config from 4.

The Rails harness inherited from legwork (engagement lifecycle, Planner loop, agent runner) is a separate concern; this store drops into it unchanged, exactly as legwork's `Rag::Store` does.

---

### Task 1: Project skeleton + engagement database bootstrap

Creates the Ruby project skeleton and the store's schema, and proves one engagement row with isolation between databases.

**Files:**
- Create: `Gemfile`
- Create: `.rspec`
- Create: `spec/spec_helper.rb`
- Create: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: nothing (first task).
- Produces:
  - `Rag::EngagementStore.new(path = ":memory:")` → store instance with schema created.
  - `#create_engagement(scan_id:)` → the `scan_id` string; raises `Rag::EngagementStore::EngagementExists` if a row already exists (one engagement per database).
  - `#engagement` → `{ scan_id:, status:, schema_version: }` hash, or `nil` if none.

- [ ] **Step 1: Create the project skeleton**

`Gemfile`:

```ruby
# frozen_string_literal: true

source "https://rubygems.org"

gem "sqlite3", ">= 2.1"

group :development, :test do
  gem "rspec", "~> 3.13"
end
```

`.rspec`:

```
--require spec_helper
--format documentation
```

`spec/spec_helper.rb`:

```ruby
# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

RSpec.configure do |config|
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.disable_monkey_patching!
  config.order = :random
end
```

- [ ] **Step 2: Write the failing test**

`spec/rag/engagement_store_spec.rb`:

```ruby
# frozen_string_literal: true

require "rag/engagement_store"

RSpec.describe Rag::EngagementStore do
  subject(:store) { described_class.new }

  describe "#create_engagement" do
    it "records the scan_id and reports pending status" do
      store.create_engagement(scan_id: "scan-42")

      expect(store.engagement).to include(scan_id: "scan-42", status: "pending")
    end

    it "allows only one engagement per database" do
      store.create_engagement(scan_id: "scan-42")

      expect { store.create_engagement(scan_id: "scan-99") }
        .to raise_error(Rag::EngagementStore::EngagementExists)
    end
  end

  it "isolates engagements across separate databases" do
    a = described_class.new
    b = described_class.new
    a.create_engagement(scan_id: "scan-a")
    b.create_engagement(scan_id: "scan-b")

    expect(a.engagement[:scan_id]).to eq("scan-a")
    expect(b.engagement[:scan_id]).to eq("scan-b")
  end
end
```

- [ ] **Step 3: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb`
Expected: FAIL — `cannot load such file -- rag/engagement_store`.

- [ ] **Step 4: Write the minimal implementation**

`lib/rag/engagement_store.rb`:

```ruby
# frozen_string_literal: true

require "sqlite3"
require "time"

module Rag
  # One isolated SQLite + FTS5 database per engagement (spec §5). Raw SQLite3,
  # not ActiveRecord, so it stays a distinct store the RAG MCP server owns.
  class EngagementStore
    SCHEMA_VERSION = 1
    EngagementExists = Class.new(StandardError)

    def initialize(path = ":memory:")
      @db = SQLite3::Database.new(path)
      @db.execute("PRAGMA foreign_keys = ON")
      setup_schema
    end

    def create_engagement(scan_id:)
      raise EngagementExists if engagement

      @db.execute(
        "INSERT INTO engagement (scan_id, status, schema_version, created_at) " \
        "VALUES (?, 'pending', ?, ?)",
        [scan_id, SCHEMA_VERSION, Time.now.utc.iso8601]
      )
      scan_id
    end

    def engagement
      row = @db.get_first_row(
        "SELECT scan_id, status, schema_version FROM engagement LIMIT 1"
      )
      row && { scan_id: row[0], status: row[1], schema_version: row[2] }
    end

    private

    def setup_schema
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS engagement (
          scan_id        TEXT NOT NULL,
          status         TEXT NOT NULL DEFAULT 'pending',
          schema_version INTEGER NOT NULL,
          created_at     TEXT NOT NULL
        );
      SQL
    end
  end
end
```

- [ ] **Step 5: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb`
Expected: PASS (3 examples, 0 failures).

- [ ] **Step 6: Commit**

```bash
git add Gemfile Gemfile.lock .rspec spec/spec_helper.rb lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): engagement store skeleton with per-db isolation"
```

---

### Task 2: Canonical surface upsert

Adds the canonical surface layer — dedup by `(method, route_pattern, param_shape)`.

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: `Rag::EngagementStore.new`, `#create_engagement`.
- Produces:
  - `#upsert_surface(method:, route_pattern:, param_shape:, scope_status: "in_scope")` → integer surface id. Idempotent: the same `(method, route_pattern, param_shape)` returns the existing id and never duplicates. `scope_status` ∈ {`in_scope`, `context_only`}.
  - `#surface_count` → integer, for assertions.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "surfaces" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  it "creates a canonical surface and returns its id" do
    id = store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")

    expect(id).to be_a(Integer)
    expect(store.surface_count).to eq(1)
  end

  it "is idempotent on (method, route_pattern, param_shape)" do
    a = store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")
    b = store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")

    expect(b).to eq(a)
    expect(store.surface_count).to eq(1)
  end

  it "distinguishes surfaces that differ by method" do
    store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")
    store.upsert_surface(method: "POST", route_pattern: "/users/{id}", param_shape: "path:id")

    expect(store.surface_count).to eq(2)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e surfaces`
Expected: FAIL — `undefined method 'upsert_surface'`.

- [ ] **Step 3: Add the schema and method**

In `setup_schema`, add to the `execute_batch` SQL (after the `engagement` table):

```sql
CREATE TABLE IF NOT EXISTS surface (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  method        TEXT NOT NULL,
  route_pattern TEXT NOT NULL,
  param_shape   TEXT NOT NULL DEFAULT '',
  scope_status  TEXT NOT NULL DEFAULT 'in_scope',
  first_seen_at TEXT NOT NULL,
  last_seen_at  TEXT NOT NULL,
  UNIQUE (method, route_pattern, param_shape)
);
```

Add the public methods to `Rag::EngagementStore`:

```ruby
def upsert_surface(method:, route_pattern:, param_shape: "", scope_status: "in_scope")
  now = Time.now.utc.iso8601
  existing = @db.get_first_value(
    "SELECT id FROM surface WHERE method = ? AND route_pattern = ? AND param_shape = ?",
    [method, route_pattern, param_shape]
  )
  if existing
    @db.execute("UPDATE surface SET last_seen_at = ? WHERE id = ?", [now, existing])
    return existing
  end
  @db.execute(
    "INSERT INTO surface (method, route_pattern, param_shape, scope_status, first_seen_at, last_seen_at) " \
    "VALUES (?, ?, ?, ?, ?, ?)",
    [method, route_pattern, param_shape, scope_status, now, now]
  )
  @db.last_insert_row_id
end

def surface_count
  @db.get_first_value("SELECT COUNT(*) FROM surface")
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e surfaces`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): canonical surface upsert deduped by method/route/param-shape"
```

---

### Task 3: Source observation upsert with revision guard

Adds the exact-observation layer linked to a surface, upserted by `(source, source_type, source_id)` and guarded by `source_revision`.

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: `#upsert_surface`.
- Produces:
  - `#upsert_observation(source:, source_type:, source_id:, source_revision:, surface_id:, url:, method:, status: nil, content_type: nil, text: nil, observed_at: nil)` → integer observation id. Upsert key is `(source, source_type, source_id)`. An incoming `source_revision` `<=` the stored revision is a **no-op** that returns the existing id unchanged.
  - `#get_observation(id)` → hash with all columns, or `nil`.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "observations" do
  subject(:store) { described_class.new }
  let(:surface_id) do
    store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")
  end
  before { store.create_engagement(scan_id: "scan-1") }

  def observe(revision:, status:)
    store.upsert_observation(
      source: "weasel", source_type: "Request", source_id: "req-7",
      source_revision: revision, surface_id: surface_id,
      url: "/users/123", method: "GET", status: status, content_type: "text/html",
      text: "hello", observed_at: "2026-07-10T00:00:00Z"
    )
  end

  it "stores an observation linked to its surface" do
    id = observe(revision: 1, status: 200)

    expect(store.get_observation(id)).to include(
      source: "weasel", source_id: "req-7", url: "/users/123", status: 200
    )
  end

  it "updates in place on a higher revision" do
    id = observe(revision: 1, status: 200)
    again = observe(revision: 2, status: 500)

    expect(again).to eq(id)
    expect(store.get_observation(id)[:status]).to eq(500)
  end

  it "ignores a stale or equal revision" do
    id = observe(revision: 2, status: 500)
    again = observe(revision: 1, status: 200)

    expect(again).to eq(id)
    expect(store.get_observation(id)[:status]).to eq(500)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e observations`
Expected: FAIL — `undefined method 'upsert_observation'`.

- [ ] **Step 3: Add the schema and methods**

In `setup_schema`, add:

```sql
CREATE TABLE IF NOT EXISTS observation (
  id              INTEGER PRIMARY KEY AUTOINCREMENT,
  surface_id      INTEGER NOT NULL REFERENCES surface(id),
  source          TEXT NOT NULL,
  source_type     TEXT NOT NULL,
  source_id       TEXT NOT NULL,
  source_revision INTEGER NOT NULL DEFAULT 0,
  url             TEXT NOT NULL,
  method          TEXT NOT NULL,
  status          INTEGER,
  content_type    TEXT,
  text            TEXT,
  observed_at     TEXT,
  UNIQUE (source, source_type, source_id)
);
```

Add the methods:

```ruby
def upsert_observation(source:, source_type:, source_id:, source_revision:,
                       surface_id:, url:, method:, status: nil,
                       content_type: nil, text: nil, observed_at: nil)
  existing = @db.get_first_row(
    "SELECT id, source_revision FROM observation WHERE source = ? AND source_type = ? AND source_id = ?",
    [source, source_type, source_id]
  )
  if existing
    id, stored_revision = existing
    return id if source_revision <= stored_revision

    @db.execute(
      "UPDATE observation SET source_revision = ?, surface_id = ?, url = ?, method = ?, " \
      "status = ?, content_type = ?, text = ?, observed_at = ? WHERE id = ?",
      [source_revision, surface_id, url, method, status, content_type, text, observed_at, id]
    )
    return id
  end
  @db.execute(
    "INSERT INTO observation (surface_id, source, source_type, source_id, source_revision, " \
    "url, method, status, content_type, text, observed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    [surface_id, source, source_type, source_id, source_revision,
     url, method, status, content_type, text, observed_at]
  )
  @db.last_insert_row_id
end

def get_observation(id)
  row = @db.get_first_row(
    "SELECT id, surface_id, source, source_type, source_id, source_revision, " \
    "url, method, status, content_type, text, observed_at FROM observation WHERE id = ?",
    [id]
  )
  return nil unless row

  { id: row[0], surface_id: row[1], source: row[2], source_type: row[3], source_id: row[4],
    source_revision: row[5], url: row[6], method: row[7], status: row[8],
    content_type: row[9], text: row[10], observed_at: row[11] }
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e observations`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): source observation upsert with revision guard"
```

---

### Task 4: Agent RAG records and the citation edge

Adds agent-created records (`hypothesis`/`reasoning`/`finding`/`summary`) and the explicit many-to-many `citation` edge to observations and other records.

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: `#upsert_observation`.
- Produces:
  - `#write_record(kind:, producer:, body:, cites_observations: [], cites_records: [])` → integer record id. `kind` validated against {`hypothesis`,`reasoning`,`finding`,`summary`}; an invalid kind raises `ArgumentError`. Each cited id becomes a `citation` row.
  - `#get_record(id)` → hash `{ id:, kind:, producer:, body:, created_at: }`, or `nil`.
  - `#cited_observations(record_id)` → array of observation hashes the record cites.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "records and citations" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  let(:observation_id) do
    surface = store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")
    store.upsert_observation(
      source: "weasel", source_type: "Request", source_id: "req-7",
      source_revision: 1, surface_id: surface, url: "/users/123", method: "GET"
    )
  end

  it "writes a finding that cites an observation" do
    id = store.write_record(
      kind: "finding", producer: "recon-agent",
      body: "IDOR on /users/{id}", cites_observations: [observation_id]
    )

    expect(store.get_record(id)).to include(kind: "finding", producer: "recon-agent")
    expect(store.cited_observations(id).map { |o| o[:id] }).to eq([observation_id])
  end

  it "rejects an unknown kind" do
    expect { store.write_record(kind: "guess", producer: "x", body: "y") }
      .to raise_error(ArgumentError)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "records and citations"`
Expected: FAIL — `undefined method 'write_record'`.

- [ ] **Step 3: Add the schema and methods**

Add a constant near the top of the class (under `SCHEMA_VERSION`):

```ruby
RECORD_KINDS = %w[hypothesis reasoning finding summary].freeze
```

In `setup_schema`, add:

```sql
CREATE TABLE IF NOT EXISTS rag_record (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  kind       TEXT NOT NULL,
  producer   TEXT NOT NULL,
  body       TEXT NOT NULL,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS citation (
  from_record_id INTEGER NOT NULL REFERENCES rag_record(id),
  to_observation_id INTEGER REFERENCES observation(id),
  to_record_id      INTEGER REFERENCES rag_record(id)
);
```

Add the methods:

```ruby
def write_record(kind:, producer:, body:, cites_observations: [], cites_records: [])
  raise ArgumentError, "unknown kind: #{kind}" unless RECORD_KINDS.include?(kind)

  @db.execute(
    "INSERT INTO rag_record (kind, producer, body, created_at) VALUES (?, ?, ?, ?)",
    [kind, producer, body, Time.now.utc.iso8601]
  )
  id = @db.last_insert_row_id
  Array(cites_observations).each do |obs_id|
    @db.execute("INSERT INTO citation (from_record_id, to_observation_id) VALUES (?, ?)", [id, obs_id])
  end
  Array(cites_records).each do |rec_id|
    @db.execute("INSERT INTO citation (from_record_id, to_record_id) VALUES (?, ?)", [id, rec_id])
  end
  id
end

def get_record(id)
  row = @db.get_first_row(
    "SELECT id, kind, producer, body, created_at FROM rag_record WHERE id = ?", [id]
  )
  row && { id: row[0], kind: row[1], producer: row[2], body: row[3], created_at: row[4] }
end

def cited_observations(record_id)
  @db.execute(
    "SELECT o.id FROM citation c JOIN observation o ON o.id = c.to_observation_id " \
    "WHERE c.from_record_id = ? AND c.to_observation_id IS NOT NULL",
    [record_id]
  ).flatten.map { |obs_id| get_observation(obs_id) }
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "records and citations"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): agent records and explicit citation edge"
```

---

### Task 5: FTS5 search with structured filters

Adds full-text search over observation text and record bodies, with structured filters (`method`, `source`, `kind`, `scope_status`).

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: `#upsert_observation`, `#write_record`.
- Produces:
  - `#search(query, kind: nil, source: nil, method: nil)` → array of `{ id:, entity:, kind:, text: }` hashes ordered by FTS rank. `entity` is `"observation"` or `"record"`. Filters are ANDed. A blank/nil query returns `[]`.

FTS quoting rule (from legwork `Rag::Store#fts_quote`): wrap the whole query as one double-quoted FTS5 string, doubling embedded quotes, so arbitrary agent text is matched as a literal phrase and never parsed as FTS syntax.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "search" do
  subject(:store) { described_class.new }
  before do
    store.create_engagement(scan_id: "scan-1")
    surface = store.upsert_surface(method: "POST", route_pattern: "/login", param_shape: "")
    store.upsert_observation(
      source: "weasel", source_type: "Response", source_id: "resp-1",
      source_revision: 1, surface_id: surface, url: "/login", method: "POST",
      text: "authentication bypass token"
    )
    store.write_record(kind: "hypothesis", producer: "agent", body: "possible IDOR on orders")
  end

  it "matches observation text" do
    results = store.search("authentication")

    expect(results.map { |r| r[:entity] }).to include("observation")
  end

  it "matches record bodies" do
    results = store.search("IDOR")

    expect(results.map { |r| r[:entity] }).to include("record")
  end

  it "filters records by kind" do
    results = store.search("IDOR", kind: "finding")

    expect(results).to be_empty
  end

  it "treats punctuation as literal, not FTS syntax" do
    expect { store.search("/login AND (") }.not_to raise_error
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e search`
Expected: FAIL — `undefined method 'search'`.

- [ ] **Step 3: Add FTS tables, triggers, and the search method**

In `setup_schema`, add the FTS virtual tables and keep them in sync from the write methods (simplest: index inline in the writers). Add to the SQL batch:

```sql
CREATE VIRTUAL TABLE IF NOT EXISTS observation_fts USING fts5(text, content='');
CREATE VIRTUAL TABLE IF NOT EXISTS record_fts USING fts5(body, content='');
```

In `upsert_observation`, after a successful INSERT (new-row branch only), index the text:

```ruby
@db.execute("INSERT INTO observation_fts (rowid, text) VALUES (?, ?)", [@db.last_insert_row_id, text.to_s]) if text
```

(Assign the id to a local before this line so the value is stable: `id = @db.last_insert_row_id` then use `id` in both the return and the FTS insert.)

In `write_record`, after obtaining `id`:

```ruby
@db.execute("INSERT INTO record_fts (rowid, body) VALUES (?, ?)", [id, body])
```

Add the search method and FTS quoting helper:

```ruby
def search(query, kind: nil, source: nil, method: nil)
  return [] if query.to_s.strip.empty?

  results = []

  obs_sql = +"SELECT o.id, o.text FROM observation_fts f JOIN observation o ON o.id = f.rowid " \
             "WHERE observation_fts MATCH ?"
  obs_params = [fts_quote(query)]
  if source
    obs_sql << " AND o.source = ?"
    obs_params << source
  end
  if method
    obs_sql << " AND o.method = ?"
    obs_params << method
  end
  obs_sql << " ORDER BY rank"
  unless kind # observations have no kind; a kind filter excludes them
    @db.execute(obs_sql, obs_params).each do |row|
      results << { id: row[0], entity: "observation", kind: nil, text: row[1] }
    end
  end

  rec_sql = +"SELECT r.id, r.kind, r.body FROM record_fts f JOIN rag_record r ON r.id = f.rowid " \
             "WHERE record_fts MATCH ?"
  rec_params = [fts_quote(query)]
  if kind
    rec_sql << " AND r.kind = ?"
    rec_params << kind
  end
  rec_sql << " ORDER BY rank"
  unless source || method # source/method are observation-only filters
    @db.execute(rec_sql, rec_params).each do |row|
      results << { id: row[0], entity: "record", kind: row[1], text: row[2] }
    end
  end

  results
end

private

def fts_quote(query)
  %("#{query.to_s.gsub('"', '""')}")
end
```

Note: `fts_quote` is already `private`; place the `private` keyword only once — if the class already has a `private` section, add `fts_quote` under it rather than repeating the keyword.

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e search`
Expected: PASS.

- [ ] **Step 5: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS (all examples green).

- [ ] **Step 6: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): FTS5 search over observations and records with filters"
```

---

### Task 6: Imported source findings and finding links

Adds imported Edgescan/Weasel findings and the link from an agent finding to an existing Weasel vulnerability or an idempotent external id (the data hooks phase-2 write-back will use).

**Files:**
- Modify: `lib/rag/engagement_store.rb`
- Test: `spec/rag/engagement_store_spec.rb`

**Interfaces:**
- Consumes: `#write_record`, `#upsert_observation`.
- Produces:
  - `#import_source_finding(source:, source_type:, source_id:, definition:, state:, cites_observations: [])` → integer id. Upsert by `(source, source_type, source_id)`; re-import updates `state`/`definition` in place.
  - `#link_finding(record_id:, weasel_vulnerability_id: nil, external_finding_id: nil)` → integer id. Exactly one of the two ids must be present, else `ArgumentError`.
  - `#finding_links(record_id)` → array of `{ weasel_vulnerability_id:, external_finding_id: }`.

- [ ] **Step 1: Write the failing test**

Append to `spec/rag/engagement_store_spec.rb`:

```ruby
RSpec.describe Rag::EngagementStore, "source findings and links" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  it "imports a source finding idempotently" do
    a = store.import_source_finding(
      source: "weasel", source_type: "Vulnerability", source_id: "v-1",
      definition: "sql_injection", state: "open"
    )
    b = store.import_source_finding(
      source: "weasel", source_type: "Vulnerability", source_id: "v-1",
      definition: "sql_injection", state: "confirmed"
    )

    expect(b).to eq(a)
    expect(store.source_finding_count).to eq(1)
  end

  it "links an agent finding to an existing weasel vulnerability" do
    record = store.write_record(kind: "finding", producer: "agent", body: "confirmed IDOR")
    store.link_finding(record_id: record, weasel_vulnerability_id: "v-9")

    expect(store.finding_links(record)).to eq([{ weasel_vulnerability_id: "v-9", external_finding_id: nil }])
  end

  it "requires exactly one link target" do
    record = store.write_record(kind: "finding", producer: "agent", body: "x")

    expect { store.link_finding(record_id: record) }.to raise_error(ArgumentError)
  end
end
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "source findings and links"`
Expected: FAIL — `undefined method 'import_source_finding'`.

- [ ] **Step 3: Add the schema and methods**

In `setup_schema`, add:

```sql
CREATE TABLE IF NOT EXISTS source_finding (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  source      TEXT NOT NULL,
  source_type TEXT NOT NULL,
  source_id   TEXT NOT NULL,
  definition  TEXT,
  state       TEXT,
  UNIQUE (source, source_type, source_id)
);
CREATE TABLE IF NOT EXISTS finding_link (
  id                     INTEGER PRIMARY KEY AUTOINCREMENT,
  record_id              INTEGER NOT NULL REFERENCES rag_record(id),
  weasel_vulnerability_id TEXT,
  external_finding_id    TEXT
);
```

Add the methods:

```ruby
def import_source_finding(source:, source_type:, source_id:, definition:, state:, cites_observations: [])
  existing = @db.get_first_value(
    "SELECT id FROM source_finding WHERE source = ? AND source_type = ? AND source_id = ?",
    [source, source_type, source_id]
  )
  if existing
    @db.execute("UPDATE source_finding SET definition = ?, state = ? WHERE id = ?",
                [definition, state, existing])
    return existing
  end
  @db.execute(
    "INSERT INTO source_finding (source, source_type, source_id, definition, state) VALUES (?, ?, ?, ?, ?)",
    [source, source_type, source_id, definition, state]
  )
  @db.last_insert_row_id
end

def source_finding_count
  @db.get_first_value("SELECT COUNT(*) FROM source_finding")
end

def link_finding(record_id:, weasel_vulnerability_id: nil, external_finding_id: nil)
  present = [weasel_vulnerability_id, external_finding_id].compact
  raise ArgumentError, "exactly one link target required" unless present.size == 1

  @db.execute(
    "INSERT INTO finding_link (record_id, weasel_vulnerability_id, external_finding_id) VALUES (?, ?, ?)",
    [record_id, weasel_vulnerability_id, external_finding_id]
  )
  @db.last_insert_row_id
end

def finding_links(record_id)
  @db.execute(
    "SELECT weasel_vulnerability_id, external_finding_id FROM finding_link WHERE record_id = ?",
    [record_id]
  ).map { |row| { weasel_vulnerability_id: row[0], external_finding_id: row[1] } }
end
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bundle exec rspec spec/rag/engagement_store_spec.rb -e "source findings and links"`
Expected: PASS.

- [ ] **Step 5: Run the full suite**

Run: `bundle exec rspec`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lib/rag/engagement_store.rb spec/rag/engagement_store_spec.rb
git commit -m "feat(rag): imported source findings and finding links"
```

---

## Self-review

**Spec coverage (§5 tables):** `engagement` (Task 1), `surface` (Task 2), `observation` (Task 3), `rag_record` + `citation` (Task 4), FTS5 search (Task 5), `source_finding` + `finding_link` (Task 6). Deferred to later Phase 1 plans with a note: `ingestion_cursor` (Plan 4 — ingestion) and `task_fingerprint` (Planner concern) — these belong to components that own them, not the bare store.

**Global-constraint coverage:** per-engagement isolation (Task 1), explicit relational provenance not JSON (citation/finding_link in Tasks 4/6), revision-guarded upsert (Task 3), two-level surface model (Tasks 2/3), raw SQLite3 + in-memory tests (all tasks).

**Type consistency:** `surface_id` returned by `#upsert_surface` (Task 2) is consumed by `#upsert_observation` (Task 3). `record_id` from `#write_record` (Task 4) is consumed by `#link_finding` (Task 6). `#search` returns `entity`/`kind`/`text` consistently (Task 5). `fts_quote` defined once, `private`.

**Note carried into Plan 2 (RAG MCP):** the MCP `rag_search`/`rag_get`/`rag_write` tools wrap these exact store methods; the live-hydration tool will add an `upsert_observation` call for `source: "weasel"` fetched-on-demand bodies.
