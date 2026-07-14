# frozen_string_literal: true

require "anthropic"

module Llm
  # Thin adapter over the anthropic SDK. Opus 4.8, adaptive summarized thinking so
  # each agent's reasoning can surface later. Auth via ANTHROPIC_API_KEY.
  class Client
    MODEL = :"claude-opus-4-8"

    def initialize(anthropic: Anthropic::Client.new, model: MODEL, max_tokens: 16_000)
      @anthropic = anthropic
      @model = model
      @max_tokens = max_tokens
    end

    def respond(system:, messages:, tools: [])
      raw = @anthropic.messages.create(**request(system, messages, tools))
      if raw.stop_reason.to_s == "max_tokens"
        Rails.logger.warn("[fizzle] LLM turn truncated at max_tokens (#{@max_tokens}); output may be incomplete")
      end
      Response.new(
        text: text_from(raw), tool_calls: tool_calls_from(raw),
        assistant_message_param: { role: "assistant", content: raw.content },
        stop_reason: raw.stop_reason, thinking: thinking_from(raw)
      )
    end

    private

    def request(system, messages, tools)
      params = { model: @model, max_tokens: @max_tokens, messages: messages,
                 thinking: { type: "adaptive", display: "summarized" } }
      params[:system_] = system if system
      params[:tools] = tools unless tools.nil? || tools.empty?
      params
    end

    def text_from(raw)
      raw.content.select { |b| b.type == :text }.map(&:text).join("\n")
    end

    def thinking_from(raw)
      raw.content.select { |b| b.type == :thinking }.map(&:thinking).join("\n")
    end

    def tool_calls_from(raw)
      raw.content.select { |b| b.type == :tool_use }.map do |b|
        { id: b.id, name: b.name.to_s, input: b.input }
      end
    end
  end
end
