# frozen_string_literal: true

module Http
  # The capture-side redaction contract (spec §4): the same header allowlist and
  # body-size policy the Weasel export applies, so agent-captured traffic never
  # leaks secrets and never bloats the RAG.
  class RedactionPolicy
    DEFAULT_SENSITIVE = %w[authorization cookie set-cookie proxy-authorization].freeze

    def initialize(max_body_bytes:, sensitive_headers: DEFAULT_SENSITIVE)
      @max_body_bytes = max_body_bytes
      @sensitive = sensitive_headers.map(&:downcase)
    end

    def redact_headers(headers)
      headers.to_h.each_with_object({}) do |(name, value), out|
        out[name] = @sensitive.include?(name.to_s.downcase) ? "[REDACTED]" : value
      end
    end

    def cap_body(body)
      text = body.to_s
      bytes = text.bytesize
      return { text: text, truncated: false, original_bytes: bytes } if bytes <= @max_body_bytes

      { text: text.byteslice(0, @max_body_bytes).scrub, truncated: true, original_bytes: bytes }
    end
  end
end
