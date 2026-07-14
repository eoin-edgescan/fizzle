# frozen_string_literal: true

require "rails_helper"

RSpec.describe "POST /engagements/:id/cancel", type: :request do
  it "moves a running engagement to cancelling" do
    e = Engagement.create!(scan_id: "s", target: "https://t/", status: "running")

    post cancel_engagement_path(e)

    expect(e.reload.status).to eq("cancelling")
    expect(response).to redirect_to(engagement_path(e))
  end

  it "is a no-op for an engagement that is not running" do
    e = Engagement.create!(scan_id: "s", target: "https://t/", status: "completed")

    post cancel_engagement_path(e)

    expect(e.reload.status).to eq("completed")
  end
end
