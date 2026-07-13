# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Engagements", type: :request do
  it "shows the new engagement form" do
    get new_engagement_path
    expect(response).to have_http_status(:ok)
  end

  it "creates an engagement and launches it" do
    allow(Engagements::Launcher).to receive(:call)

    post engagements_path, params: { engagement: { scan_id: "17", target: "https://t/", objective: "find IDOR" } }

    engagement = Engagement.last
    expect(engagement.scan_id).to eq("17")
    expect(Engagements::Launcher).to have_received(:call).with(engagement)
    expect(response).to redirect_to(engagement_path(engagement))
  end

  it "redirects the report action when no pdf exists yet" do
    engagement = Engagement.create!(scan_id: "1", target: "https://t/")
    get report_engagement_path(engagement)
    expect(response).to redirect_to(engagement_path(engagement))
  end

  it "renders the live timeline containers on show" do
    engagement = Engagement.create!(scan_id: "1", target: "https://t/", status: "running")
    run = engagement.agent_runs.create!(role: "recon", name: "recon", status: "running")
    engagement.events.create!(kind: "mcp_call", name: "rag_search", detail: "q -> 3 hits", agent_run: run)

    get engagement_path(engagement)

    expect(response.body).to include('id="agent_runs"')
    expect(response.body).to include("recon")
    expect(response.body).to include("rag_search")
  end

  it "lists engagements on index" do
    Engagement.create!(scan_id: "42", target: "https://t/")
    get engagements_path
    expect(response.body).to include("42")
  end
end
