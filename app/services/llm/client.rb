# frozen_string_literal: true

require "anthropic"
require "json"

module Llm
  # Thin adapter over the anthropic SDK. Opus 4.8, adaptive summarized thinking so
  # each agent's reasoning can surface later. Auth via ANTHROPIC_API_KEY.
  #
  # Uses the streaming API with a bounded request timeout. A non-streaming call at
  # this max_tokens can hang indefinitely: the SDK derives its non-streaming timeout
  # from a per-model token table that has no entry for claude-opus-4-8, so the guard
  # that would otherwise force streaming never fires — a stalled turn then wedges the
  # engagement's background thread forever. Streaming keeps the connection active and
  # lets an idle stall trip the timeout, so a stuck turn fails fast (the Launcher
  # rescue marks the engagement failed) instead of hanging.
  class Client
    MODEL = :"claude-opus-4-8"
    REQUEST_TIMEOUT = 300 # seconds; idle/read cap so a stalled turn can't hang the engagement

    def initialize(anthropic: Anthropic::Client.new(timeout: REQUEST_TIMEOUT), model: MODEL, max_tokens: 16_000)
      @anthropic = anthropic
      @model = model
      @max_tokens = max_tokens
    end

    def respond(system:, messages:, tools: [])
      raw = @anthropic.messages.stream(**request(system, messages, tools)).accumulated_message
      if raw.stop_reason.to_s == "max_tokens"
        Rails.logger.warn("[fizzle] LLM turn truncated at max_tokens (#{@max_tokens}); output may be incomplete")
      end
      Response.new(
        text: text_from(raw), tool_calls: tool_calls_from(raw),
        assistant_message_param: { role: "assistant", content: assistant_content(raw) },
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
        { id: b.id, name: b.name.to_s, input: parsed_input(b) }
      end
    end

    # A streamed tool_use block exposes its input as the raw accumulated JSON
    # string (the parsed value lives on .parsed only when the tool was registered
    # with the stream helper). Normalise to a Hash so tool dispatch and the
    # assistant round-trip both get an object, matching the non-streaming shape.
    def parsed_input(block)
      raw = block.input
      return raw if raw.is_a?(Hash)
      return {} unless raw.is_a?(String) && !raw.strip.empty?

      JSON.parse(raw)
    rescue JSON::ParserError
      {}
    end

    # Preserve every block (so thinking signatures survive the round-trip) but
    # rebuild tool_use blocks with a Hash input, so the next request serialises
    # the tool input as a JSON object rather than the raw string.
    def assistant_content(raw)
      raw.content.map do |b|
        next b unless b.type == :tool_use

        { type: "tool_use", id: b.id, name: b.name.to_s, input: parsed_input(b) }
      end
    end
  end
end
