# frozen_string_literal: true

require "json"
require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe "rag_hydrate" do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end

  let(:observation_id) do
    surface = store.upsert_surface(method: "GET", route_pattern: "/js/app.js", param_shape: "")
    store.upsert_observation(
      source: "weasel", source_type: "Response", source_id: "resp-9",
      source_revision: 1, surface_id: surface, url: "/js/app.js", method: "GET", text: nil
    )
  end

  it "fetches, persists, and returns the merged observation" do
    hydrator = lambda do |source:, source_type:, source_id:|
      expect([source, source_type, source_id]).to eq(["weasel", "Response", "resp-9"])
      { text: "var secret = 1", content_type: "application/javascript", status: 200 }
    end
    client = Mcp::RagAgentClient.new(Mcp::RagServer.build(store, hydrator: hydrator))

    result = client.hydrate(observation_id)

    expect(result).to include("text" => "var secret = 1", "status" => 200)
    expect(store.get_observation(observation_id)[:text]).to eq("var secret = 1")
  end

  it "reports unavailable when no hydrator is configured" do
    client = Mcp::RagAgentClient.new(Mcp::RagServer.build(store))

    expect(client.hydrate(observation_id)).to eq("error" => "hydration unavailable")
  end
end
