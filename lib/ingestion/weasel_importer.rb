# frozen_string_literal: true

require "ingestion/normalizer"

module Ingestion
  # Continuous cursor import (spec seam ①). Polls from the last committed cursor,
  # normalizes each record, and commits the cursor only after the page's records
  # are committed, so retries and resumes are idempotent. `pages` is injected, so
  # the same importer runs against Weasel's REST feed or faked pages.
  class WeaselImporter
    SOURCE = "weasel"

    def initialize(store:, pages:, scope_policy:, on_batch: nil)
      @store = store
      @pages = pages
      @scope = scope_policy
      @on_batch = on_batch
    end

    def import_available(limit: 100)
      processed = 0
      loop do
        cursor = @store.last_cursor(SOURCE)
        page = @pages.fetch(cursor: cursor, limit: limit).transform_keys(&:to_sym)
        records = page[:records] || []
        records.each { |r| Normalizer.normalize(store: @store, record: r, scope_policy: @scope) }
        next_cursor = page[:next_cursor]
        @store.commit_cursor(SOURCE, next_cursor)
        @on_batch&.call(count: records.size, cursor: next_cursor)
        processed += 1
        break if next_cursor == cursor
      end
      processed
    end
  end
end
