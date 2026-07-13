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
        records.each { |r| ingest(r) }
        next_cursor = page[:next_cursor]
        @store.commit_cursor(SOURCE, next_cursor)
        @on_batch&.call(count: records.size, cursor: next_cursor)
        processed += 1
        break if next_cursor == cursor
      end
      processed
    end

    private

    # Surface records become canonical surfaces + observations; finding records
    # (Weasel vulnerabilities) become source findings so agents enrich them.
    # A single record that cannot be processed (e.g. an unparseable URL) is
    # logged and skipped rather than aborting the whole import batch.
    def ingest(record)
      r = record.transform_keys(&:to_sym)
      if r[:type].to_s == "finding"
        @store.import_source_finding(
          source: r.fetch(:source), source_type: r.fetch(:source_type), source_id: r.fetch(:source_id),
          definition: r[:definition], state: r[:state]
        )
      else
        Normalizer.normalize(store: @store, record: r, scope_policy: @scope)
      end
    rescue StandardError => e
      warn "[ingestion] skipped record #{r&.dig(:source_id).inspect}: #{e.class}: #{e.message}"
    end
  end
end
