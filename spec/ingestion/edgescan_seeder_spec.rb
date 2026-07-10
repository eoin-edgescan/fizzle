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
