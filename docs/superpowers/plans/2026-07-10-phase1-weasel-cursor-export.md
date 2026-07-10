# Phase 1 — Weasel Cursor Export Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.
>
> **This plan modifies the `weasel` repository** (`~/Development/weasel`), not Fizzle. Ruby 3.3.3, Rails, MySQL, RSpec + FactoryBot, jbuilder views. All changes are additive and read-only; none touch the existing crawl/scan/check flow.

**Goal:** Expose Weasel's per-scan crawl surface and findings to Fizzle as a versioned, read-only, resumable cursor feed — the real backing for Fizzle's already-built `WeaselImporter` (Plan 4), which consumes `pages.fetch(cursor:, limit:) → { records:, next_cursor: }`.

**Architecture:** A new `ScanExportController#show` action, scoped to a scan by `weaver_id` (Weasel's existing `find_scan`). An opaque composite cursor encodes a per-stream `(updated_at, id)` watermark, so creates and later updates are both observed and resume is safe. A `Weasel::Export::Feed` builds an ordered page across streams; a `Weasel::Export::Redactor` strips sensitive headers, caps text bodies, and omits large/binary bodies (leaving metadata + a source id for on-demand hydration). Response bodies live in S3, so they are always metadata-only and hydrated later via Fizzle's `rag_hydrate`.

**Tech Stack:** Rails, MySQL, jbuilder, RSpec, FactoryBot.

## Global Constraints

- Read-only. No mutation of scan state; no change to crawl/scan/check flow (spec §7 "Weasel changes are additive and isolated").
- `scan_id` request param = Weasel `weaver_id` (existing `ApplicationController#find_scan`).
- Cursor is opaque to Fizzle; a page whose `next_cursor` equals the requested cursor means "caught up" (matches Fizzle `WeaselImporter`'s convention).
- Records match the shape Fizzle's `Normalizer` / `import_source_finding` consume; `source: "weasel"`, `source_revision` = the row's `updated_at` epoch (monotonic, drives Fizzle's revision guard).
- Weasel owns redaction: sensitive headers (`Cookie`, `Authorization`, `Set-Cookie`, …) and configured body fields never cross the boundary; text bodies capped to a configured size; larger/binary bodies omitted with MIME type, byte size, content hash, truncated flag.
- Follow Weasel conventions: `ApplicationController`, `json_response`/jbuilder, presenter objects, FactoryBot specs, frozen_string_literal, edgecop style.
- Second-precision `updated_at` → the cursor watermark is composite `(updated_at, id)` so same-second ties are stable.
- DRY, YAGNI, TDD, frequent commits (on a dedicated branch).

## Record shapes (what Fizzle consumes)

Surface record (one per `Request`, response metadata folded in):

```json
{ "type": "surface", "source": "weasel", "source_type": "Request", "source_id": "123",
  "source_revision": 1752192000, "method": "GET", "url": "https://t/users/9",
  "status": 200, "content_type": "application/json",
  "text": "<capped request body or null>",
  "body": { "mime": "application/json", "bytes": 5120, "sha256": "…", "omitted": true } }
```

Finding record (one per `Vulnerability`):

```json
{ "type": "finding", "source": "weasel", "source_type": "Vulnerability", "source_id": "77",
  "source_revision": 1752192000, "definition": "sql_injection", "state": "open",
  "url": "https://t/login", "method": "POST" }
```

Response bodies are never inline (they are in S3); `status`/`content_type`/`body.bytes` come from the `Response` row, and the body is hydrated on demand by `source_id`.

## Streams and the cursor

The opaque cursor is Base64(JSON) of per-stream watermarks:

```
{ "requests": [<updated_at_epoch>, <last_id>], "vulnerabilities": [<updated_at_epoch>, <last_id>] }
```

Each poll, for each stream, selects rows for the scan where `(updated_at, id) > watermark`, ordered by `(updated_at, id)`, limited to a per-stream share of `limit`; merges into one `records` array; advances each watermark to the max emitted; returns the new cursor. When no stream has new rows, `next_cursor == cursor` (caught up).

---

### Task 1: Read-only export route + controller skeleton

**Files (weasel repo):**
- Modify: `config/routes.rb`
- Create: `app/controllers/scan_export_controller.rb`
- Test: `spec/requests/scan_export_spec.rb`

**Interfaces:**
- Produces: `GET /scans/:scan_id/export?cursor=&limit=` → `200 { records: [], next_cursor: "<opaque>" }` for a known scan with no data; `404` for an unknown `scan_id` (existing `RecordNotFound` handling in `ExceptionHandler`).

- [ ] **Step 1: Write the failing request spec**

`spec/requests/scan_export_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Scan export", :type => :request do
  let(:scan) { create(:scan) }

  it "returns an empty page with a cursor for a scan with no data" do
    get "/scans/#{scan.weaver_id}/export"

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body["records"]).to eq([])
    expect(body).to have_key("next_cursor")
  end

  it "404s for an unknown scan" do
    get "/scans/does-not-exist/export"

    expect(response).to have_http_status(:not_found)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb`
Expected: FAIL — routing error / no controller.

- [ ] **Step 3: Add the route**

In `config/routes.rb`, alongside the other `scans/...` routes:

```ruby
get "scans/:scan_id/export", :to => "scan_export#show"
```

- [ ] **Step 4: Add the controller**

`app/controllers/scan_export_controller.rb`:

```ruby
# frozen_string_literal: true

# Read-only, resumable cursor feed of a scan's crawl surface and findings,
# consumed by Fizzle's ingestion pipeline. Additive; does not touch scan flow.
class ScanExportController < ApplicationController
  before_action :find_scan

  def show
    feed = Weasel::Export::Feed.new(@scan)
    page = feed.page(:cursor => params[:cursor], :limit => params[:limit])
    json_response(:records => page.records, :next_cursor => page.next_cursor)
  end
end
```

- [ ] **Step 5: Add a minimal Feed so the empty case passes**

`lib/weasel/export/feed.rb`:

```ruby
# frozen_string_literal: true

module Weasel
  module Export
    # Builds one ordered export page across streams from an opaque cursor.
    class Feed
      Page = Struct.new(:records, :next_cursor, :keyword_init => true)
      DEFAULT_LIMIT = 200

      def initialize(scan)
        @scan = scan
      end

      def page(cursor:, limit:)
        Cursor.decode(cursor) # validated below; empty page for now
        Page.new(:records => [], :next_cursor => cursor.to_s)
      end
    end
  end
end
```

`lib/weasel/export/cursor.rb`:

```ruby
# frozen_string_literal: true

require "base64"
require "json"

module Weasel
  module Export
    # Opaque, resumable cursor: Base64(JSON) of per-stream (updated_at, id)
    # watermarks. Unknown/blank decodes to an empty watermark set.
    module Cursor
      module_function

      def decode(token)
        return {} if token.to_s.empty?

        JSON.parse(Base64.urlsafe_decode64(token))
      rescue ArgumentError, JSON::ParserError
        {}
      end

      def encode(watermarks)
        Base64.urlsafe_encode64(JSON.generate(watermarks))
      end

      def watermark(watermarks, stream)
        watermarks[stream] || [0, 0]
      end
    end
  end
end
```

Ensure `lib/` is autoloaded/eager-loaded for `Weasel::Export` (Weasel already loads `lib/weasel`; confirm `config.autoload_paths`/`eager_load_paths` include it, else `require` in an initializer).

- [ ] **Step 6: Run to verify it passes**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb`
Expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add config/routes.rb app/controllers/scan_export_controller.rb lib/weasel/export/
git commit -m "[FIZZLE] read-only scan export endpoint skeleton"
```

---

### Task 2: Surface stream (requests + folded response metadata), redacted

**Files (weasel repo):**
- Create: `lib/weasel/export/redactor.rb`
- Create: `app/presenters/scan_export/surface_presenter.rb`
- Modify: `lib/weasel/export/feed.rb`
- Test: `spec/lib/weasel/export/redactor_spec.rb`
- Test: `spec/requests/scan_export_spec.rb`

**Interfaces:**
- `Weasel::Export::Redactor.new(max_body_bytes:)` with `#redact_headers(hash)` and `#body(text, mime:)` → `{ text:, meta: { mime:, bytes:, sha256:, omitted: } }` (text present only when small and textual).
- `ScanExport::SurfacePresenter.new(request).as_json` → the surface record hash above.
- `Feed#page` emits surface records for `Request`s in `(updated_at, id)` order after the `requests` watermark, advancing it.

- [ ] **Step 1: Write the failing redactor spec**

`spec/lib/weasel/export/redactor_spec.rb`:

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Weasel::Export::Redactor do
  subject(:redactor) { described_class.new(:max_body_bytes => 8) }

  it "redacts sensitive headers case-insensitively" do
    out = redactor.redact_headers("Cookie" => ["a=1"], "Accept" => ["text/html"])

    expect(out).to eq("Cookie" => "[REDACTED]", "Accept" => ["text/html"])
  end

  it "omits an oversized body but keeps metadata" do
    result = redactor.body("0123456789", :mime => "text/plain")

    expect(result[:text]).to be_nil
    expect(result[:meta]).to include(:bytes => 10, :omitted => true)
    expect(result[:meta][:sha256]).to be_a(String)
  end

  it "keeps a small textual body" do
    result = redactor.body("hi", :mime => "text/plain")

    expect(result[:text]).to eq("hi")
    expect(result[:meta][:omitted]).to be(false)
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/lib/weasel/export/redactor_spec.rb`
Expected: FAIL — uninitialized constant.

- [ ] **Step 3: Write the redactor**

`lib/weasel/export/redactor.rb`:

```ruby
# frozen_string_literal: true

require "digest"

module Weasel
  module Export
    # Weasel-side redaction: sensitive headers never cross the boundary; text
    # bodies are capped; larger/binary bodies are omitted with metadata for
    # on-demand hydration.
    class Redactor
      SENSITIVE = %w[cookie set-cookie authorization proxy-authorization].freeze
      TEXTUAL = /\A(text\/|application\/(json|xml|javascript|x-www-form-urlencoded))/i

      def initialize(max_body_bytes:)
        @max_body_bytes = max_body_bytes
      end

      def redact_headers(headers)
        headers.to_h.each_with_object({}) do |(name, value), out|
          out[name] = SENSITIVE.include?(name.to_s.downcase) ? "[REDACTED]" : value
        end
      end

      def body(text, mime:)
        raw = text.to_s
        bytes = raw.bytesize
        meta = { :mime => mime, :bytes => bytes, :sha256 => Digest::SHA256.hexdigest(raw) }
        keep = mime.to_s.match?(TEXTUAL) && bytes <= @max_body_bytes
        { :text => keep ? raw : nil, :meta => meta.merge(:omitted => !keep) }
      end
    end
  end
end
```

- [ ] **Step 4: Run to verify it passes**

Run: `bundle exec rspec spec/lib/weasel/export/redactor_spec.rb`
Expected: PASS.

- [ ] **Step 5: Write the surface presenter**

`app/presenters/scan_export/surface_presenter.rb`:

```ruby
# frozen_string_literal: true

module ScanExport
  # One crawled Request (+ its Response's metadata) as a Fizzle surface record.
  class SurfacePresenter
    def initialize(request, redactor:)
      @request = request
      @redactor = redactor
    end

    def as_json(*)
      response = @request.response
      body = @redactor.body(@request.body, :mime => request_mime)
      {
        :type => "surface", :source => "weasel", :source_type => "Request",
        :source_id => @request.id.to_s, :source_revision => revision,
        :method => @request.method, :url => @request.url,
        :status => response&.status_code, :content_type => content_type(response),
        :text => body[:text], :body => body[:meta]
      }
    end

    private

    def revision
      [@request.updated_at, @request.response&.updated_at].compact.max.to_i
    end

    def request_mime
      Array(@request.headers.to_h["Content-Type"]).first.to_s
    end

    def content_type(response)
      Array(response&.headers&.to_h&.dig("Content-Type")).first
    end
  end
end
```

- [ ] **Step 6: Add the surface stream to the Feed**

Replace `lib/weasel/export/feed.rb`'s `page` with a stream-driven build:

```ruby
def page(cursor:, limit:)
  watermarks = Cursor.decode(cursor)
  page_limit = (limit || DEFAULT_LIMIT).to_i.clamp(1, DEFAULT_LIMIT)
  records = []
  new_watermarks = watermarks.dup

  wm = Cursor.watermark(watermarks, "requests")
  requests = @scan.requests.crawled
                  .where("(UNIX_TIMESTAMP(updated_at) > ?) OR (UNIX_TIMESTAMP(updated_at) = ? AND id > ?)", wm[0], wm[0], wm[1])
                  .order(Arel.sql("UNIX_TIMESTAMP(updated_at), id")).limit(page_limit).includes(:response)
  requests.each do |request|
    records << ScanExport::SurfacePresenter.new(request, :redactor => redactor).as_json
    new_watermarks["requests"] = [request.updated_at.to_i, request.id]
  end

  Page.new(:records => records, :next_cursor => Cursor.encode(new_watermarks))
end

private

def redactor
  @redactor ||= Weasel::Export::Redactor.new(:max_body_bytes => MAX_BODY_BYTES)
end
```

Add constants near `DEFAULT_LIMIT`: `MAX_BODY_BYTES = 64_000`. Keep the empty-cursor case working (an all-zero watermark selects everything; a scan with no crawled requests yields `[]` and a cursor encoding the unchanged watermarks).

- [ ] **Step 7: Extend the request spec**

Append to `spec/requests/scan_export_spec.rb`:

```ruby
it "exports crawled requests as surface records and advances the cursor" do
  request = create(:request, :scan => scan, :status => "crawled",
                   :url => "https://t/users/9", :method => "GET", :headers => {})
  create(:response, :request => request, :scan => scan, :status_code => 200,
         :headers => { "Content-Type" => ["application/json"] })

  get "/scans/#{scan.weaver_id}/export"
  body = JSON.parse(response.body)

  record = body["records"].find { |r| r["source_id"] == request.id.to_s }
  expect(record).to include("type" => "surface", "source" => "weasel", "status" => 200,
                            "content_type" => "application/json")
  expect(body["next_cursor"]).not_to be_empty

  get "/scans/#{scan.weaver_id}/export", :params => { :cursor => body["next_cursor"] }
  expect(JSON.parse(response.body)["records"]).to eq([])
end
```

(Adjust the `:request`/`:response` factory names and the `crawled` scope value to match Weasel's actual factories and `Request.crawled`.)

- [ ] **Step 8: Run to verify it passes**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb spec/lib/weasel/export/redactor_spec.rb`
Expected: PASS.

- [ ] **Step 9: Commit**

```bash
git add lib/weasel/export/redactor.rb app/presenters/scan_export/ lib/weasel/export/feed.rb spec/
git commit -m "[FIZZLE] export surface stream (requests + response metadata), redacted"
```

---

### Task 3: Findings stream (vulnerabilities)

**Files (weasel repo):**
- Create: `app/presenters/scan_export/finding_presenter.rb`
- Modify: `lib/weasel/export/feed.rb`
- Test: `spec/requests/scan_export_spec.rb`

**Interfaces:**
- `ScanExport::FindingPresenter.new(vulnerability).as_json` → the finding record shape.
- `Feed#page` also emits `vulnerabilities` after their watermark, advancing it. Findings and surfaces share one `records` array and one composite cursor.

- [ ] **Step 1: Write the failing spec**

Append to `spec/requests/scan_export_spec.rb`:

```ruby
it "exports vulnerabilities as finding records" do
  vuln = create(:vulnerability, :scan => scan) # definition + scan_task per Weasel factories

  get "/scans/#{scan.weaver_id}/export"
  record = JSON.parse(response.body)["records"].find { |r| r["type"] == "finding" }

  expect(record).to include("source" => "weasel", "source_type" => "Vulnerability",
                            "source_id" => vuln.id.to_s)
  expect(record).to have_key("definition")
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb -e vulnerabilities`
Expected: FAIL — no finding records emitted.

- [ ] **Step 3: Write the finding presenter**

`app/presenters/scan_export/finding_presenter.rb`:

```ruby
# frozen_string_literal: true

module ScanExport
  # One Weasel Vulnerability as a Fizzle finding record (so agents enrich, not
  # re-discover). check_name/url are delegated by the Vulnerability model.
  class FindingPresenter
    def initialize(vulnerability)
      @vulnerability = vulnerability
    end

    def as_json(*)
      {
        :type => "finding", :source => "weasel", :source_type => "Vulnerability",
        :source_id => @vulnerability.id.to_s,
        :source_revision => @vulnerability.updated_at.to_i,
        :definition => @vulnerability.check_name,
        :state => "open",
        :url => safe_url, :method => nil
      }
    end

    private

    def safe_url
      @vulnerability.url
    rescue StandardError
      nil
    end
  end
end
```

- [ ] **Step 4: Add the findings stream to the Feed**

In `Feed#page`, after the requests block and before building `Page`:

```ruby
wm = Cursor.watermark(watermarks, "vulnerabilities")
vulns = @scan.vulnerabilities
             .where("(UNIX_TIMESTAMP(updated_at) > ?) OR (UNIX_TIMESTAMP(updated_at) = ? AND id > ?)", wm[0], wm[0], wm[1])
             .order(Arel.sql("UNIX_TIMESTAMP(updated_at), id")).limit(page_limit)
vulns.each do |vuln|
  records << ScanExport::FindingPresenter.new(vuln).as_json
  new_watermarks["vulnerabilities"] = [vuln.updated_at.to_i, vuln.id]
end
```

- [ ] **Step 5: Run to verify it passes**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb`
Expected: PASS.

- [ ] **Step 6: Run the new specs together and commit**

Run: `bundle exec rspec spec/requests/scan_export_spec.rb spec/lib/weasel/export/redactor_spec.rb`
Expected: PASS.

```bash
git add app/presenters/scan_export/finding_presenter.rb lib/weasel/export/feed.rb spec/
git commit -m "[FIZZLE] export findings stream (vulnerabilities)"
```

---

## Fizzle-side follow-up (NOT in this plan)

Fizzle's `WeaselImporter` (Plan 4) currently routes every record through `Normalizer` (→ surface + observation). To consume the **finding** stream it needs a one-branch extension: route `record["type"] == "finding"` to `store.import_source_finding` instead. Surface records already flow end-to-end today. This is a small, isolated Fizzle change tracked separately; it is why the export tags every record with `type`.

The **scan-config** (authorized scope, allowed methods, throttle) that Fizzle's `ScopePolicy`/`OutboundGuard` need is a sibling read-only endpoint (`GET /scans/:scan_id/policy`), deferred here because it is consumed as configuration, not as cursor records.

## Self-review

**Spec coverage (§ seam ①):** versioned read-only scan-scoped export (Task 1); cursor covering creates + updates via `(updated_at, id)` watermark, resumable, caught-up convention (Tasks 1–3); surface stream from serializers with redaction + body caps + omitted-body metadata (Task 2); findings so agents enrich (Task 3); Weasel-side redaction of sensitive headers/bodies (Task 2). Response bodies correctly metadata-only (S3), hydrated later.

**Placeholder scan:** the factory/scope names in specs are flagged for adjustment to Weasel's actual `FactoryBot` definitions and `Request.crawled` value — the one place the plan cannot be verbatim without the repo's factories. Everything else is complete code.

**Type consistency:** `Cursor.encode/decode/watermark` used consistently in `Feed`. `Redactor#body` returns `{ text:, meta: }` consumed by `SurfacePresenter`. Every record carries `type`/`source`/`source_type`/`source_id`/`source_revision`, matching Fizzle's `Normalizer` (surface) and `import_source_finding` (finding). `next_cursor == cursor` when caught up, matching Fizzle `WeaselImporter`.

**Verification note:** running these specs requires Weasel's MySQL `weasel_test` DB to be schema-loaded (`bin/rails db:test:prepare`). MySQL is reachable locally; the test DB currently reports pending migrations, so a schema load is a prerequisite step.
