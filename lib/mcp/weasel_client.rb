# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module Mcp
  # Fizzle's path to the Weasel MCP endpoint. Mirrors RagAgentClient's JSON-RPC
  # shape, but over HTTP with a bearer token. The transport is injected (`http`)
  # so the harness is tested without the network. Serialised with a mutex so
  # concurrent sub-agent threads never interleave a frame.
  class WeaselClient
    def initialize(base_url:, token:, http: nil)
      @uri = URI.parse(base_url)
      @token = token
      @http = http || method(:post_over_net_http)
      @mutex = Mutex.new
      @id = 0
    end

    def request(scan_id:, method:, url:, headers: [], body: nil, max_body_bytes: 8_192)
      call("weasel_request",
           { scan_id: scan_id, method: method, url: url,
             headers: headers, body: body, max_body_bytes: max_body_bytes }.compact)
    end

    def report_vulnerability(scan_id:, title:, detail:, request_ids:, finding_key: nil)
      call("weasel_report_vulnerability",
           { scan_id: scan_id, title: title, detail: detail,
             request_ids: request_ids, finding_key: finding_key }.compact)
    end

    private

    def call(name, arguments)
      @mutex.synchronize do
        @id += 1
        frame = { jsonrpc: "2.0", id: @id, method: "tools/call",
                  params: { name: name, arguments: arguments } }
        response = JSON.parse(@http.call(JSON.generate(frame)))
        raise "Weasel MCP error calling #{name}: #{response['error']}" if response["error"]

        JSON.parse(response.dig("result", "content", 0, "text"))
      end
    end

    def post_over_net_http(json)
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl = (@uri.scheme == "https")
      post = Net::HTTP::Post.new(@uri.request_uri,
                                 "Content-Type" => "application/json",
                                 "Authorization" => "Bearer #{@token}")
      post.body = json
      raw_body_or_raise(http.request(post))
    end

    # Extracted so the non-2xx path can be exercised without a real socket: a
    # test can hand this a bare Net::HTTPResponse built without a connection.
    def raw_body_or_raise(response)
      return response.body if response.is_a?(Net::HTTPSuccess)

      snippet = response.body.to_s[0, 200]
      raise "Weasel MCP HTTP #{response.code}: #{snippet.empty? ? response.message : snippet}"
    end
  end
end
