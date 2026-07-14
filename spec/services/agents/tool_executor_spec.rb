# frozen_string_literal: true

require "rails_helper"
require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe Agents::ToolExecutor do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:rag) { Mcp::RagAgentClient.new(Mcp::RagServer.build(store)) }
  let(:events) { [] }
  let(:executor) do
    described_class.new(rag: rag, producer: "recon",
                        events: ->(kind:, name:, detail:) { events << [kind, name] })
  end

  it "writes a finding through rag_write and emits an event" do
    out = executor.call(name: "rag_write", input: { "kind" => "finding", "body" => "IDOR" }, id: "1")

    expect(JSON.parse(out)).to have_key("id")
    expect(events).to include(["mcp_call", "rag_write"])
  end

  it "searches through rag_search" do
    executor.call(name: "rag_write", input: { "kind" => "hypothesis", "body" => "idor on orders" }, id: "1")

    out = executor.call(name: "rag_search", input: { "query" => "idor" }, id: "2")

    expect(JSON.parse(out).map { |r| r["entity"] }).to include("record")
  end

  it "reports blocked when http_request has no requester" do
    out = executor.call(name: "http_request", input: { "method" => "GET", "url" => "http://t/" }, id: "3")

    expect(JSON.parse(out)).to include("blocked" => true)
    expect(events).to include(["hook_fire", "http_request"])
  end

  it "returns a recoverable error string when a tool call fails instead of raising" do
    out = executor.call(name: "rag_write", input: { "kind" => "bogus", "body" => "x" }, id: "4")

    expect(out).to match(/error/i)
    expect(out).to include("bogus")
  end

  it "advertises the valid rag_write kinds in the tool schema" do
    spec = described_class.tool_specs(active_testing: false).find { |t| t[:name] == "rag_write" }

    expect(spec[:input_schema][:properties][:kind][:enum]).to include("finding", "plan")
  end
end
