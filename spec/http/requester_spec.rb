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
