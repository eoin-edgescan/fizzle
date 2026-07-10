# frozen_string_literal: true

require "http/redaction_policy"

RSpec.describe Http::RedactionPolicy do
  subject(:policy) { described_class.new(max_body_bytes: 8) }

  it "redacts sensitive headers case-insensitively" do
    result = policy.redact_headers("Authorization" => "Bearer x", "Accept" => "text/html", "cookie" => "sid=1")

    expect(result).to eq("Authorization" => "[REDACTED]", "Accept" => "text/html", "cookie" => "[REDACTED]")
  end

  it "caps an oversized body and flags truncation" do
    result = policy.cap_body("0123456789")

    expect(result[:text]).to eq("01234567")
    expect(result[:truncated]).to be(true)
    expect(result[:original_bytes]).to eq(10)
  end

  it "leaves a small body intact" do
    result = policy.cap_body("hi")

    expect(result).to eq(text: "hi", truncated: false, original_bytes: 2)
  end
end
