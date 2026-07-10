# frozen_string_literal: true

module Ingestion
  # The customer-authorized testing boundary, from Weasel's scan config. A url
  # inside it is eligible for active testing; outside it is context-only.
  class ScopePolicy
    def initialize(prefixes:)
      @prefixes = Array(prefixes)
    end

    def in_scope?(canonical_url)
      @prefixes.any? { |prefix| canonical_url.start_with?(prefix) }
    end
  end
end
