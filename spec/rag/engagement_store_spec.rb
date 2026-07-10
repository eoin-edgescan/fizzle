# frozen_string_literal: true

require "rag/engagement_store"

RSpec.describe Rag::EngagementStore do
  subject(:store) { described_class.new }

  describe "#create_engagement" do
    it "records the scan_id and reports pending status" do
      store.create_engagement(scan_id: "scan-42")

      expect(store.engagement).to include(scan_id: "scan-42", status: "pending")
    end

    it "allows only one engagement per database" do
      store.create_engagement(scan_id: "scan-42")

      expect { store.create_engagement(scan_id: "scan-99") }
        .to raise_error(Rag::EngagementStore::EngagementExists)
    end
  end

  it "isolates engagements across separate databases" do
    a = described_class.new
    b = described_class.new
    a.create_engagement(scan_id: "scan-a")
    b.create_engagement(scan_id: "scan-b")

    expect(a.engagement[:scan_id]).to eq("scan-a")
    expect(b.engagement[:scan_id]).to eq("scan-b")
  end
end
