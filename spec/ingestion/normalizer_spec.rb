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
