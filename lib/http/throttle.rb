# frozen_string_literal: true

module Http
  # Per-host request spacing honoring Weasel's throttle (spec §4). Pure and
  # deterministic: the caller passes `now`, and delay_for records the effective
  # send time so successive requests to one host queue at min_interval spacing.
  class Throttle
    def initialize(min_interval_seconds:)
      @min_interval = min_interval_seconds.to_f
      @next_free = {}
    end

    def delay_for(host, now:)
      earliest = @next_free[host] ? [now, @next_free[host]].max : now
      delay = earliest - now
      @next_free[host] = earliest + @min_interval
      delay
    end
  end
end
