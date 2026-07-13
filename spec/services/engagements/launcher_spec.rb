# frozen_string_literal: true

require "rails_helper"

RSpec.describe Engagements::Launcher do
  it "builds a runner for the engagement and calls it" do
    engagement = Engagement.create!(scan_id: "scan-1", target: "https://t/")
    called = false
    factory = ->(**_kw) { double(call: (called = true)) }

    described_class.call(engagement, runner_factory: factory, async: false)

    expect(called).to be(true)
  end
end
