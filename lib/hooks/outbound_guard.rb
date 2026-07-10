# frozen_string_literal: true

require "uri"
require "ingestion/route_deriver"

module Hooks
  # Pre-hook (spec §4, §7): the enforcement boundary for agent HTTP. Refuses any
  # request outside Weasel's authorized scope or allowed methods, and applies
  # throttle, before the request is sent. Pure decision + throttle side effect;
  # fails closed on anything it cannot parse.
  class OutboundGuard
    def initialize(scope_policy:, allowed_methods:, throttle: nil,
                   sleeper: ->(s) { sleep s }, clock: -> { Time.now.to_f })
      @scope = scope_policy
      @allowed_methods = allowed_methods.map(&:upcase)
      @throttle = throttle
      @sleeper = sleeper
      @clock = clock
    end

    def check(method:, url:)
      canonical = Ingestion::RouteDeriver.derive(url)[:canonical_url]
      host = URI.parse(canonical).host
      raise URI::InvalidURIError if host.nil?

      unless @allowed_methods.include?(method.to_s.upcase)
        return decision(false, "method_not_allowed", "method #{method} not allowed")
      end
      unless @scope.in_scope?(canonical)
        return decision(false, "out_of_scope", "REFUSED out-of-scope #{canonical}")
      end

      waited = 0.0
      if @throttle
        waited = @throttle.delay_for(host, now: @clock.call)
        @sleeper.call(waited) if waited.positive?
      end
      decision(true, nil, "allowed #{canonical}", waited: waited)
    rescue URI::InvalidURIError, TypeError
      decision(false, "unparseable", "REFUSED unparseable url #{url.inspect}")
    end

    private

    def decision(allowed, reason, detail, waited: 0.0)
      { allowed: allowed, reason: reason, detail: "outbound_guard: #{detail}", waited: waited }
    end
  end
end
