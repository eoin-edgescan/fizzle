# frozen_string_literal: true

require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe Mcp::RagAgentClient do
  subject(:client) { described_class.new(Mcp::RagServer.build(store)) }

  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  it "round-trips a write, search, and get" do
    id = client.write(kind: "finding", producer: "agent", body: "IDOR on /orders/{id}")

    expect(id).to be_a(Integer)
    expect(client.search("IDOR").map { |r| r["entity"] }).to include("record")
    expect(client.get("record", id)).to include("body" => "IDOR on /orders/{id}")
  end

  it "serializes concurrent writes without interleaving" do
    threads = 10.times.map do |i|
      Thread.new { client.write(kind: "reasoning", producer: "agent", body: "note #{i}") }
    end
    ids = threads.map(&:value)

    expect(ids.uniq.size).to eq(10)
  end
end
