# frozen_string_literal: true

require "rails_helper"

RSpec.describe Reports::Pdf do
  it "writes a non-empty pdf from markdown" do
    engagement = Engagement.create!(scan_id: "1", target: "https://t/")
    dir = Rails.root.join("tmp", "reports_test")

    path = described_class.generate(engagement: engagement, markdown: "# Findings\n\nAn **IDOR** on /orders.", dir: dir)

    expect(File.exist?(path)).to be(true)
    expect(File.size(path)).to be > 0
    expect(File.read(path, 4)).to eq("%PDF")
  ensure
    FileUtils.rm_rf(Rails.root.join("tmp", "reports_test"))
  end
end
