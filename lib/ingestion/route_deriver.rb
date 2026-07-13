# frozen_string_literal: true

require "uri"

module Ingestion
  # Conservative URL canonicalization + route-pattern derivation (spec seam ②,
  # §10). Only numeric, UUID, and long-hex path segments are templated; slugs
  # stay literal so two observations are never assumed interchangeable.
  module RouteDeriver
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    NUM  = /\A\d+\z/
    HEX  = /\A[0-9a-f]{16,}\z/i

    module_function

    def derive(raw_url)
      uri = safe_parse(raw_url)
      scheme = (uri.scheme || "http").downcase
      authority = authority_for(uri, scheme)
      path = uri.path.to_s.empty? ? "/" : uri.path

      pattern_segments = []
      param_types = []
      path.split("/", -1).each_with_index do |seg, i|
        type = param_type(seg)
        if type
          pattern_segments << "{#{type}}"
          param_types << "seg#{i}:#{type}"
        else
          pattern_segments << seg
        end
      end

      query_pairs = uri.query ? URI.decode_www_form(uri.query) : []
      query_names = query_pairs.map(&:first).uniq.sort
      sorted_query = query_pairs.sort_by(&:first)

      canonical = +"#{scheme}://#{authority}#{path}"
      canonical << "?#{URI.encode_www_form(sorted_query)}" unless sorted_query.empty?

      shape = []
      shape << "path:#{param_types.join(',')}" unless param_types.empty?
      shape << "query:#{query_names.join(',')}" unless query_names.empty?

      {
        canonical_url: canonical,
        route_pattern: "#{authority}#{pattern_segments.join('/')}",
        param_shape: shape.join(";")
      }
    end

    # Real crawl URLs can contain characters the strict URI parser rejects (an
    # unencoded space, e.g. ".../Copy of tempfile.php"). Fall back to escaping so
    # one such URL doesn't blow up the whole import.
    def safe_parse(raw_url)
      URI.parse(raw_url)
    rescue URI::InvalidURIError => e
      raise e unless raw_url.is_a?(String)

      URI.parse(URI::DEFAULT_PARSER.escape(raw_url))
    end

    def authority_for(uri, scheme)
      host = (uri.host || "").downcase
      port = uri.port
      default = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
      default || port.nil? ? host : "#{host}:#{port}"
    end

    def param_type(seg)
      return "uuid" if seg.match?(UUID)
      return "id" if seg.match?(NUM)
      return "hash" if seg.match?(HEX)

      nil
    end
  end
end
