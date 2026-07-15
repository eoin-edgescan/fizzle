# frozen_string_literal: true

require "json"
require "rag/engagement_store"
require "mcp/rag_server"

RSpec.describe Mcp::RagServer do
  subject(:server) { described_class.build(store) }

  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  def call_tool(name, arguments)
    request = { jsonrpc: "2.0", id: 1, method: "tools/call",
                params: { name: name, arguments: arguments } }
    response = JSON.parse(server.handle_json(JSON.generate(request)))
    raise "tool error: #{response['error']}" if response["error"]

    JSON.parse(response.dig("result", "content", 0, "text"))
  end

  it "writes a record and returns its id" do
    result = call_tool("rag_write", { kind: "hypothesis", producer: "agent", body: "possible IDOR" })

    expect(result["id"]).to be_a(Integer)
  end

  it "searches records written through the tool" do
    call_tool("rag_write", { kind: "hypothesis", producer: "agent", body: "possible IDOR on orders" })

    results = call_tool("rag_search", { query: "IDOR" })

    expect(results.map { |r| r["entity"] }).to include("record")
  end

  it "gets a record by entity and id" do
    id = call_tool("rag_write", { kind: "finding", producer: "agent", body: "confirmed" })["id"]

    result = call_tool("rag_get", { entity: "record", id: id })

    expect(result).to include("kind" => "finding", "body" => "confirmed")
  end

  it "links a finding record to a weasel vulnerability" do
    id = call_tool("rag_write", { kind: "finding", producer: "agent", body: "confirmed" })["id"]

    result = call_tool("rag_link_finding", { record_id: id, weasel_vulnerability_id: 42 })

    expect(result).to eq("ok" => true)
    # weasel_vulnerability_id is a TEXT column (see engagement_store_spec); SQLite's
    # TEXT affinity stringifies the bound integer on storage.
    expect(store.finding_links(id)).to eq([{ weasel_vulnerability_id: "42", external_finding_id: nil }])
  end
end
