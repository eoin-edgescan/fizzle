# frozen_string_literal: true

require "ingestion/normalizer"

module Hooks
  # Post-hook (spec §4): every allowed agent request/response is captured as an
  # agent_http observation. The body is capped and stored (citable evidence); the
  # response returned to the agent has sensitive headers redacted.
  class EvidenceCapture
    def initialize(store:, scope_policy:, redaction:)
      @store = store
      @scope = scope_policy
      @redaction = redaction
    end

    def capture(source_id:, request:, response:, observed_at: nil)
      capped = @redaction.cap_body(response[:body])
      result = Ingestion::Normalizer.normalize(
        store: @store, scope_policy: @scope,
        record: {
          source: "agent_http", source_type: "AgentRequest", source_id: source_id, source_revision: 1,
          method: request[:method], url: request[:url], status: response[:status],
          content_type: response[:content_type], text: capped[:text], observed_at: observed_at
        }
      )
      {
        observation_id: result[:observation_id],
        redacted_headers: @redaction.redact_headers(response[:headers] || {}),
        body: capped[:text],
        truncated: capped[:truncated]
      }
    end
  end
end
