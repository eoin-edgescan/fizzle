# frozen_string_literal: true

module Http
  # Ties the outbound hooks around an injected executor (spec §4). The guard runs
  # first; a blocked request never reaches the executor, so nothing is sent. An
  # allowed request is executed, then captured as evidence before returning.
  class Requester
    def initialize(guard:, capture:, executor:)
      @guard = guard
      @capture = capture
      @executor = executor
    end

    def request(method:, url:, source_id:, headers: {})
      decision = @guard.check(method: method, url: url)
      return { blocked: true, reason: decision[:reason] } unless decision[:allowed]

      response = @executor.call(method: method, url: url, headers: headers)
      captured = @capture.capture(
        source_id: source_id,
        request: { method: method, url: url, headers: headers },
        response: response
      )
      {
        blocked: false, status: response[:status],
        observation_id: captured[:observation_id],
        body: captured[:body], truncated: captured[:truncated]
      }
    end
  end
end
