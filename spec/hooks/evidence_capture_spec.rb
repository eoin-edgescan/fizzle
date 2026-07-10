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
    # Body fits within the 8-byte cap so it is stored whole and searchable.
    id = capture.capture(
      source_id: "areq-2",
      request: { method: "GET", url: "http://target.example/x", headers: {} },
      response: { status: 200, content_type: "text/html", body: "idorbug", headers: {} }
    )[:observation_id]

    expect(store.search("idorbug", source: "agent_http").map { |r| r[:id] }).to include(id)
  end
end
