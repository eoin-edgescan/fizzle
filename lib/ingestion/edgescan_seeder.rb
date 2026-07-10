# frozen_string_literal: true

require "ingestion/normalizer"

module Ingestion
  # One-time Edgescan seed (spec seam ⓪). Read-only, code-driven, runs once per
  # engagement. Durable sitemap becomes surfaces/observations (context-only when
  # outside the authorized boundary); prior findings become source_findings.
  class EdgescanSeeder
    SOURCE = "edgescan"

    def initialize(store:, client:, scope_policy:, on_batch: nil)
      @store = store
      @client = client
      @scope = scope_policy
      @on_batch = on_batch
    end

    def seed
      return :already_seeded if @store.seed_complete?(SOURCE)

      records = @client.sitemap
      records.each { |r| Normalizer.normalize(store: @store, record: r, scope_policy: @scope) }
      @client.findings.each do |f|
        f = f.transform_keys(&:to_sym)
        @store.import_source_finding(
          source: SOURCE, source_type: f.fetch(:source_type), source_id: f.fetch(:source_id),
          definition: f[:definition], state: f[:state]
        )
      end
      @store.mark_seed_complete(SOURCE)
      @on_batch&.call(count: records.size, cursor: nil)
      :seeded
    end
  end
end
