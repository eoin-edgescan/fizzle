# frozen_string_literal: true

require "json"

module Mcp
  # The harness/agent path to the RAG — only through the MCP tools (spec §3, §6).
  # Issues JSON-RPC tools/call to an MCP::Server over the in-process transport
  # (MCP::Server#handle_json), serialised with a mutex so concurrent sub-agent
  # threads never interleave a request frame.
  class RagAgentClient
    def initialize(server)
      @server = server
      @mutex = Mutex.new
      @id = 0
    end

    def search(query, kind: nil, source: nil, method: nil)
      call("rag_search", { query: query, kind: kind, source: source, method: method }.compact)
    end

    def get(entity, id)
      call("rag_get", entity: entity, id: id)
    end

    def write(kind:, producer:, body:, cites_observations: [], cites_records: [])
      call("rag_write", kind: kind, producer: producer, body: body,
                        cites_observations: cites_observations, cites_records: cites_records)["id"]
    end

    def hydrate(observation_id)
      call("rag_hydrate", observation_id: observation_id)
    end

    def link_finding(record_id:, weasel_vulnerability_id:)
      call("rag_link_finding", record_id: record_id, weasel_vulnerability_id: weasel_vulnerability_id)
    end

    private

    def call(name, arguments)
      @mutex.synchronize do
        @id += 1
        request = { jsonrpc: "2.0", id: @id, method: "tools/call",
                    params: { name: name, arguments: arguments } }
        response = JSON.parse(@server.handle_json(JSON.generate(request)))
        raise "MCP error calling #{name}: #{response['error']}" if response["error"]

        JSON.parse(response.dig("result", "content", 0, "text"))
      end
    end
  end
end
