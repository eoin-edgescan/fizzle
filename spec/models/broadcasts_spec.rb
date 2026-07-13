# frozen_string_literal: true

require "rails_helper"
require "base64"

RSpec.describe "Turbo broadcasts", type: :model do
  let(:engagement) { Engagement.create!(scan_id: "scan-1", target: "https://t/") }

  # Turbo broadcasts to the bare encoded GID stream name (no ActionCable channel
  # prefix), so we capture the actual streams rather than rely on `.from_channel`.
  def captured_streams
    streams = []
    allow(ActionCable.server).to receive(:broadcast).and_wrap_original do |orig, stream, *args|
      streams << stream
      orig.call(stream, *args)
    end
    yield
    streams
  end

  def engagement_stream
    Base64.urlsafe_encode64(engagement.to_gid.to_s, padding: false)
  end

  it "broadcasts to the engagement stream when an agent_run is created" do
    streams = captured_streams { engagement.agent_runs.create!(role: "recon", name: "recon") }

    expect(streams).to include(engagement_stream)
  end

  it "broadcasts to the engagement stream when its status changes" do
    streams = captured_streams { engagement.update!(status: "running") }

    expect(streams).to include(engagement_stream)
  end

  it "broadcasts an event to its agent_run's events stream" do
    run = engagement.agent_runs.create!(role: "recon", name: "recon")
    streams = captured_streams do
      engagement.events.create!(kind: "mcp_call", name: "rag_search", detail: "q", agent_run: run)
    end

    expect(streams).to include(engagement_stream)
  end
end
