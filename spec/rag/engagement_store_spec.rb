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

RSpec.describe Rag::EngagementStore, "observations" do
  subject(:store) { described_class.new }
  before { store.create_engagement(scan_id: "scan-1") }

  let(:surface_id) do
    store.upsert_surface(method: "GET", route_pattern: "/users/{id}", param_shape: "path:id")
  end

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

  it "accepts a plan record (the planner records its plan)" do
    id = store.write_record(kind: "plan", producer: "planner", body: "the test plan")

    expect(store.get_record(id)).to include(kind: "plan")
  end
end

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

  it "is idempotent: re-linking the same record and vulnerability does not duplicate" do
    record = store.write_record(kind: "finding", producer: "agent", body: "confirmed IDOR")
    store.link_finding(record_id: record, weasel_vulnerability_id: "v-9")
    store.link_finding(record_id: record, weasel_vulnerability_id: "v-9")

    expect(store.finding_links(record)).to eq([{ weasel_vulnerability_id: "v-9", external_finding_id: nil }])
  end

  it "requires exactly one link target" do
    record = store.write_record(kind: "finding", producer: "agent", body: "x")

    expect { store.link_finding(record_id: record) }.to raise_error(ArgumentError)
  end
end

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
