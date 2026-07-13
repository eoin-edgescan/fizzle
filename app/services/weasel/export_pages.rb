# frozen_string_literal: true

require "net/http"
require "json"
require "uri"

module Weasel
  # The Plan 4 `pages` port, backed by Weasel's real cursor export endpoint.
  class ExportPages
    def initialize(base_url:, scan_id:, http: Net::HTTP)
      @base_url = base_url
      @scan_id = scan_id
      @http = http
    end

    def fetch(cursor:, limit:)
      uri = URI.join(@base_url, "/scans/#{@scan_id}/export")
      uri.query = URI.encode_www_form({ cursor: cursor, limit: limit }.compact)
      body = JSON.parse(@http.get_response(uri).body)
      { records: body["records"], next_cursor: body["next_cursor"] }
    end
  end
end
