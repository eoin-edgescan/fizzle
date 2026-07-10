# frozen_string_literal: true

require "ingestion/route_deriver"

module Ingestion
  # One raw source record -> a canonical surface + an exact observation
  # (spec seam ②). Reconciliation is implicit: records deriving the same
  # (method, route_pattern, param_shape) share a surface; their exact
  # observations stay separate, keyed by (source, source_type, source_id).
  module Normalizer
    module_function

    def normalize(store:, record:, scope_policy:)
      r = record.transform_keys(&:to_sym)
      derived = RouteDeriver.derive(r.fetch(:url))
      scope_status = scope_policy.in_scope?(derived[:canonical_url]) ? "in_scope" : "context_only"

      surface_id = store.upsert_surface(
        method: r.fetch(:method), route_pattern: derived[:route_pattern],
        param_shape: derived[:param_shape], scope_status: scope_status
      )
      observation_id = store.upsert_observation(
        source: r.fetch(:source), source_type: r.fetch(:source_type), source_id: r.fetch(:source_id),
        source_revision: r.fetch(:source_revision), surface_id: surface_id,
        url: derived[:canonical_url], method: r.fetch(:method), status: r[:status],
        content_type: r[:content_type], text: r[:text], observed_at: r[:observed_at]
      )
      { surface_id: surface_id, observation_id: observation_id, scope_status: scope_status }
    end
  end
end
