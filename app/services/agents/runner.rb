# frozen_string_literal: true

module Agents
  # Drives one Claude tool-use loop: ask, run any tool calls via the injected
  # executor, feed results back, repeat until the model stops calling tools (or
  # max_turns). LLM and executor are injected so the loop is tested offline.
  class Runner
    # Raised when the injected `cancelled` predicate reports a stop request, so the
    # tool-use loop unwinds cleanly for the conductor to mark the engagement cancelled.
    Cancelled = Class.new(StandardError)

    Result = Data.define(:text, :thinking)

    def initialize(llm:, tool_executor:, max_turns: 30, cancelled: -> { false })
      @llm = llm
      @tool_executor = tool_executor
      @max_turns = max_turns
      @cancelled = cancelled
    end

    def run(system:, user_prompt:, tools: [])
      messages = [{ role: "user", content: user_prompt }]
      last = Result.new(text: "", thinking: "")

      @max_turns.times do
        raise Cancelled if @cancelled.call

        response = @llm.respond(system: system, messages: messages, tools: tools)
        messages << response.assistant_message_param
        last = Result.new(text: response.text, thinking: response.thinking) unless response.text.to_s.empty?
        return Result.new(text: response.text, thinking: response.thinking) if response.tool_calls.empty?

        results = response.tool_calls.map do |call|
          content = @tool_executor.call(name: call[:name], input: call[:input], id: call[:id])
          { type: "tool_result", tool_use_id: call[:id], content: content }
        end
        messages << { role: "user", content: results }
      end

      last
    end
  end
end
