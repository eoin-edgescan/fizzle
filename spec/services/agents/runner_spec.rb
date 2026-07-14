# frozen_string_literal: true

require "rails_helper"

RSpec.describe Agents::Runner do
  Resp = Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)

  it "runs a tool call then returns the final text" do
    responses = [
      Resp.new(text: "", thinking: "t", assistant_message_param: { role: "assistant", content: [] },
               tool_calls: [{ id: "c1", name: "rag_search", input: { "query" => "x" } }]),
      Resp.new(text: "done", thinking: "t2", assistant_message_param: { role: "assistant", content: [] },
               tool_calls: [])
    ]
    llm = double
    allow(llm).to receive(:respond).and_return(*responses)
    calls = []
    executor = ->(name:, input:, id:) { calls << [name, input, id]; "TOOL_OUTPUT" }

    result = described_class.new(llm: llm, tool_executor: executor)
             .run(system: "s", user_prompt: "u", tools: [{ name: "rag_search" }])

    expect(result.text).to eq("done")
    expect(calls).to eq([["rag_search", { "query" => "x" }, "c1"]])
  end
end

RSpec.describe Agents::Runner, "cancellation" do
  Resp = Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true) unless defined?(Resp)

  it "raises Cancelled before calling the llm when a stop is already requested" do
    llm = double
    expect(llm).not_to receive(:respond)
    runner = described_class.new(llm: llm, tool_executor: ->(name:, input:, id:) { "ok" }, cancelled: -> { true })

    expect { runner.run(system: "s", user_prompt: "u", tools: []) }
      .to raise_error(Agents::Runner::Cancelled)
  end

  it "stops between turns when cancellation flips true mid-run" do
    calls = 0
    stop = false
    llm = Object.new
    llm.define_singleton_method(:respond) do |system:, messages:, tools:|
      calls += 1
      Resp.new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
               tool_calls: [{ id: "c#{calls}", name: "noop", input: {} }])
    end
    executor = ->(name:, input:, id:) { stop = true; "ok" } # request stop after the first tool call

    runner = described_class.new(llm: llm, tool_executor: executor, cancelled: -> { stop })

    expect { runner.run(system: "s", user_prompt: "u", tools: []) }.to raise_error(Agents::Runner::Cancelled)
    expect(calls).to eq(1) # one turn ran, then cancelled before turn 2
  end
end

RSpec.describe Agents::Runner, "turn budget" do
  it "defaults to a 30-turn budget" do
    calls = 0
    llm = Object.new
    llm.define_singleton_method(:respond) do |system:, messages:, tools:|
      calls += 1
      Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)
        .new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
             tool_calls: [{ id: "c#{calls}", name: "noop", input: {} }])
    end
    executor = ->(name:, input:, id:) { "ok" }

    described_class.new(llm: llm, tool_executor: executor).run(system: "s", user_prompt: "u", tools: [])

    expect(calls).to eq(30)
  end
end
