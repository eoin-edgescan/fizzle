# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::Client do
  # Minimal fakes mirroring the SDK block shapes the client reads.
  Block = Struct.new(:type, :text, :thinking, :id, :name, :input, keyword_init: true)
  Raw = Struct.new(:content, :stop_reason, keyword_init: true)

  let(:anthropic) { double(messages: messages) }
  let(:messages) { double }

  it "normalises text, thinking, and tool calls" do
    raw = Raw.new(stop_reason: "tool_use", content: [
      Block.new(type: :text, text: "hello"),
      Block.new(type: :thinking, thinking: "hmm"),
      Block.new(type: :tool_use, id: "t1", name: :rag_search, input: { "query" => "idor" })
    ])
    allow(messages).to receive(:create).and_return(raw)

    response = described_class.new(anthropic: anthropic).respond(system: "sys", messages: [], tools: [])

    expect(response.text).to eq("hello")
    expect(response.thinking).to eq("hmm")
    expect(response.tool_calls).to eq([{ id: "t1", name: "rag_search", input: { "query" => "idor" } }])
  end

  it "sends the configured max_tokens (default 16000)" do
    raw = Raw.new(stop_reason: "end_turn", content: [Block.new(type: :text, text: "hi")])
    expect(messages).to receive(:create).with(hash_including(max_tokens: 16_000)).and_return(raw)

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end

  it "logs a warning when a turn is truncated at max_tokens" do
    raw = Raw.new(stop_reason: "max_tokens", content: [Block.new(type: :text, text: "truncated")])
    allow(messages).to receive(:create).and_return(raw)
    expect(Rails.logger).to receive(:warn).with(/max_tokens/)

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end
end
