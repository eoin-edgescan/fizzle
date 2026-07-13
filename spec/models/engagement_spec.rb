# frozen_string_literal: true

require "rails_helper"

RSpec.describe Engagement, type: :model do
  it "requires scan_id and target and defaults to pending" do
    engagement = described_class.new(scan_id: "scan-1", target: "https://t/")

    expect(engagement).to be_valid
    expect(engagement.status).to eq("pending")
  end

  it "owns agent runs and events" do
    engagement = described_class.create!(scan_id: "scan-1", target: "https://t/")
    run = engagement.agent_runs.create!(role: "recon", name: "recon")
    engagement.events.create!(kind: "mcp_call", name: "rag_search", agent_run: run)

    expect(engagement.agent_runs).to include(run)
    expect(engagement.events.first.agent_run).to eq(run)
  end
end
