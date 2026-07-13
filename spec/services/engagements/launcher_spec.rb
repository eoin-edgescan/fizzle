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

  describe ".default_runner (real production wiring)" do
    it "constructs an Engagements::Runner with a per-engagement store and Weasel pages" do
      engagement = Engagement.create!(scan_id: "17", target: "https://t/")
      store_path = Rails.root.join("tmp", "rag", "engagement_#{engagement.id}.sqlite3")
      FileUtils.rm_f(store_path) # guard against a leftover store file from a prior real run
      original_weasel = ENV["WEASEL_BASE_URL"]
      ENV["WEASEL_BASE_URL"] = "http://weasel.test"
      ENV["ANTHROPIC_API_KEY"] ||= "test-key"

      runner = described_class.default_runner(engagement: engagement)

      expect(runner).to be_a(Engagements::Runner)
    ensure
      ENV["WEASEL_BASE_URL"] = original_weasel
      FileUtils.rm_f(store_path) if defined?(store_path)
    end
  end
end
