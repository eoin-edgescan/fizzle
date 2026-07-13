# frozen_string_literal: true

require "rails_helper"
require_relative "../../../app/services/weasel/export_pages"

RSpec.describe Weasel::ExportPages do
  describe "#fetch" do
    let(:base_url) { "https://api.example.com" }
    let(:scan_id) { "scan-123" }
    let(:http) { double }
    let(:response) { double(body: "") }

    subject { described_class.new(base_url:, scan_id:, http:) }

    context "when cursor is nil" do
      it "GETs the URL without cursor param" do
        captured_uri = nil
        allow(http).to receive(:get_response) do |uri|
          captured_uri = uri
          response
        end
        allow(response).to receive(:body).and_return(
          JSON.generate({ "records" => [], "next_cursor" => nil })
        )

        subject.fetch(cursor: nil, limit: 50)

        expect(captured_uri.to_s).to include("https://api.example.com/scans/scan-123/export?limit=50")
        expect(captured_uri.to_s).not_to include("cursor=")
      end
    end

    context "when cursor is provided" do
      it "GETs the URL with cursor param" do
        captured_uri = nil
        allow(http).to receive(:get_response) do |uri|
          captured_uri = uri
          response
        end
        allow(response).to receive(:body).and_return(
          JSON.generate({ "records" => [], "next_cursor" => nil })
        )

        subject.fetch(cursor: "abc123", limit: 50)

        expect(captured_uri.to_s).to include("cursor=abc123")
        expect(captured_uri.to_s).to include("limit=50")
        expect(captured_uri.to_s).to include("https://api.example.com/scans/scan-123/export")
      end
    end

    context "response parsing" do
      it "returns records and next_cursor from JSON response" do
        allow(http).to receive(:get_response).and_return(response)
        expected_records = [
          { "id" => 1, "title" => "Page 1" },
          { "id" => 2, "title" => "Page 2" }
        ]
        expected_next_cursor = "cursor-456"
        allow(response).to receive(:body).and_return(
          JSON.generate({
            "records" => expected_records,
            "next_cursor" => expected_next_cursor
          })
        )

        result = subject.fetch(cursor: nil, limit: 50)

        expect(result).to eq({
          records: expected_records,
          next_cursor: expected_next_cursor
        })
      end
    end
  end
end
