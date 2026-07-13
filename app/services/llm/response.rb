# frozen_string_literal: true

module Llm
  # Normalised model turn so the runner/tests don't depend on the raw SDK shape.
  Response = Data.define(:text, :tool_calls, :assistant_message_param, :stop_reason, :thinking)
end
