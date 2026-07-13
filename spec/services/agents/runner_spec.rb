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
