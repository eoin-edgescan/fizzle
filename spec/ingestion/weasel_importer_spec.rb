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
    { type: "surface", source: "weasel", source_type: "Request", source_id: id, source_revision: 1,
      method: "GET", url: url }
  end

  def finding(id, definition)
    { type: "finding", source: "weasel", source_type: "Vulnerability", source_id: id,
      source_revision: 1, definition: definition, state: "open" }
  end

  it "imports two pages and advances the cursor" do
    pages = FakePages.new(
      nil => { records: [rec("r1", "http://target.example/a")], next_cursor: "c1" },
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

  it "routes finding records to source findings, and surfaces to observations" do
    pages = FakePages.new(
      nil => { records: [rec("r1", "http://target.example/a"), finding("v1", "sql_injection")],
               next_cursor: "c1" },
      "c1" => { records: [], next_cursor: "c1" }
    )

    described_class.new(store: store, pages: pages, scope_policy: scope).import_available

    expect(store.source_finding_count).to eq(1)
    expect(store.surface_count).to eq(1)
    expect(store.search("sql_injection")).to eq([]) # findings are not indexed as observations
  end

  it "skips a record it cannot normalize instead of aborting the batch" do
    pages = FakePages.new(
      nil => { records: [rec("r1", "http://target.example/ok"),
                         { source: "weasel", source_type: "Request", source_id: "bad",
                           source_revision: 1, method: "GET", url: nil }],
               next_cursor: "c1" },
      "c1" => { records: [], next_cursor: "c1" }
    )
    importer = described_class.new(store: store, pages: pages, scope_policy: scope)

    expect { importer.import_available }.to output(/skipp/i).to_stderr
    expect(store.get_observation(1)[:source_id]).to eq("r1")
    expect(store.instance_variable_get(:@db).get_first_value("SELECT COUNT(*) FROM observation")).to eq(1)
  end

  it "is replay-safe: re-importing the same pages adds no duplicate observations" do
    pages = FakePages.new(
      nil => { records: [rec("r1", "http://target.example/a")], next_cursor: "c1" },
      "c1" => { records: [], next_cursor: "c1" }
    )
    described_class.new(store: store, pages: pages, scope_policy: scope).import_available
    store.commit_cursor("weasel", nil) # rewind as if a resume re-reads from the start
    described_class.new(store: store, pages: pages, scope_policy: scope).import_available

    expect(store.get_observation(1)[:source_id]).to eq("r1")
    expect(store.instance_variable_get(:@db).get_first_value("SELECT COUNT(*) FROM observation")).to eq(1)
  end
end
