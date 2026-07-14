# frozen_string_literal: true

require "rails_helper"

RSpec.describe Llm::Client do
  # Minimal fakes mirroring the SDK block shapes the client reads.
  Block = Struct.new(:type, :text, :thinking, :id, :name, :input, keyword_init: true)
  Raw = Struct.new(:content, :stop_reason, keyword_init: true)

  let(:anthropic) { double(messages: messages) }
  let(:messages) { double }

  # The SDK streaming helper: #stream returns a stream whose #accumulated_message
  # drains the events and returns the final Message.
  def stream_yielding(raw)
    double("stream", accumulated_message: raw)
  end

  it "streams and normalises text, thinking, and tool calls" do
    raw = Raw.new(stop_reason: "tool_use", content: [
      Block.new(type: :text, text: "hello"),
      Block.new(type: :thinking, thinking: "hmm"),
      Block.new(type: :tool_use, id: "t1", name: :rag_search, input: { "query" => "idor" })
    ])
    allow(messages).to receive(:stream).and_return(stream_yielding(raw))

    response = described_class.new(anthropic: anthropic).respond(system: "sys", messages: [], tools: [])

    expect(response.text).to eq("hello")
    expect(response.thinking).to eq("hmm")
    expect(response.tool_calls).to eq([{ id: "t1", name: "rag_search", input: { "query" => "idor" } }])
  end

  it "sends the configured max_tokens (default 16000) over the streaming API" do
    raw = Raw.new(stop_reason: "end_turn", content: [Block.new(type: :text, text: "hi")])
    expect(messages).to receive(:stream).with(hash_including(max_tokens: 16_000)).and_return(stream_yielding(raw))

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end

  it "logs a warning when a turn is truncated at max_tokens" do
    raw = Raw.new(stop_reason: "max_tokens", content: [Block.new(type: :text, text: "truncated")])
    allow(messages).to receive(:stream).and_return(stream_yielding(raw))
    expect(Rails.logger).to receive(:warn).with(/max_tokens/)

    described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])
  end

  it "parses a streamed tool_use whose input arrives as a raw JSON string" do
    raw = Raw.new(stop_reason: "tool_use", content: [
      Block.new(type: :tool_use, id: "t2", name: :rag_search, input: '{"query":"idor"}')
    ])
    allow(messages).to receive(:stream).and_return(stream_yielding(raw))

    response = described_class.new(anthropic: anthropic).respond(system: nil, messages: [], tools: [])

    expect(response.tool_calls).to eq([{ id: "t2", name: "rag_search", input: { "query" => "idor" } }])
  end

  it "round-trips the assistant tool_use with a Hash input (not the raw JSON string), preserving other blocks" do
    raw = Raw.new(stop_reason: "tool_use", content: [
      Block.new(type: :thinking, thinking: "reasoning"),
      Block.new(type: :tool_use, id: "t3", name: :rag_search, input: '{"query":"idor"}')
    ])
    allow(messages).to receive(:stream).and_return(stream_yielding(raw))

    content = described_class.new(anthropic: anthropic)
              .respond(system: nil, messages: [], tools: []).assistant_message_param[:content]

    tool_block = content.find { |b| b.is_a?(Hash) && b[:type] == "tool_use" }
    expect(tool_block[:input]).to eq({ "query" => "idor" })
    # non-tool blocks pass through untouched so thinking signatures survive the round-trip
    expect(content).to include(have_attributes(type: :thinking))
  end

  it "builds the default anthropic client with a bounded request timeout so a stalled turn can't hang" do
    fake = instance_double(Anthropic::Client)
    expect(Anthropic::Client).to receive(:new)
      .with(hash_including(timeout: Llm::Client::REQUEST_TIMEOUT)).and_return(fake)

    described_class.new

    expect(Llm::Client::REQUEST_TIMEOUT).to be_a(Numeric).and(be <= 600)
  end
end
