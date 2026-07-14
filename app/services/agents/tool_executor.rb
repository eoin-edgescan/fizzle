# frozen_string_literal: true

require "json"

module Agents
  # Wires the engagement's tools for one agent: the RAG MCP tools (the only door
  # to source data) and, when active testing is enabled, the policy-checked
  # outbound requester. Emits a UI event per call. `producer` tags rag_write.
  class ToolExecutor
    RAG_TOOLS = %w[rag_search rag_get rag_write rag_hydrate].freeze

    def initialize(rag:, producer:, events:, requester: nil)
      @rag = rag
      @producer = producer
      @events = events
      @requester = requester
    end

    def call(name:, input:, id: nil)
      dispatch(name, input.transform_keys(&:to_s), id)
    rescue StandardError => e
      # A malformed tool call must not abort the engagement — return the error to
      # the model as a tool result so the agent can correct and retry.
      emit("tool_error", "#{name} failed: #{e.message}")
      "error: #{e.message}"
    end

    def dispatch(name, input, id)
      case name.to_s
      when "rag_search" then rag_search(input)
      when "rag_get"    then rag_get(input)
      when "rag_write"  then rag_write(input)
      when "rag_hydrate" then rag_hydrate(input)
      when "http_request" then http_request(input, id)
      else "unknown tool: #{name}"
      end
    end

    def self.tool_specs(active_testing:)
      specs = [
        tool("rag_search", "FTS5 search the engagement RAG.", { query: { type: "string" } }, %w[query]),
        tool("rag_get", "Fetch an observation or record.", { entity: { type: "string" }, id: { type: "integer" } }, %w[entity id]),
        tool("rag_write", "Store an agent record; returns its id.",
             { kind: { type: "string", enum: Rag::EngagementStore::RECORD_KINDS },
               body: { type: "string" },
               cites_observations: { type: "array", items: { type: "integer" } } }, %w[kind body]),
        tool("rag_hydrate", "Fetch an observation's omitted body from Weasel.",
             { observation_id: { type: "integer" } }, %w[observation_id])
      ]
      if active_testing
        specs << tool("http_request", "Send a policy-checked HTTP request to the in-scope target.",
                      { method: { type: "string" }, url: { type: "string" } }, %w[method url])
      end
      specs
    end

    def self.tool(name, description, properties, required)
      { name: name, description: description,
        input_schema: { type: "object", properties: properties, required: required } }
    end

    private

    def rag_search(input)
      results = @rag.search(input["query"], kind: input["kind"], source: input["source"], method: input["method"])
      emit("rag_search", "query=#{input['query'].inspect} -> #{results.size} hits")
      JSON.generate(results)
    end

    def rag_get(input)
      emit("rag_get", "#{input['entity']}##{input['id']}")
      JSON.generate(@rag.get(input["entity"], input["id"]))
    end

    def rag_write(input)
      id = @rag.write(kind: input["kind"], producer: @producer, body: input["body"],
                      cites_observations: input["cites_observations"] || [])
      emit("rag_write", "#{input['kind']} -> rag##{id}")
      JSON.generate(id: id)
    end

    def rag_hydrate(input)
      emit("rag_hydrate", "observation##{input['observation_id']}")
      JSON.generate(@rag.hydrate(input["observation_id"]))
    end

    def http_request(input, id)
      unless @requester
        emit("http_request", "http_request blocked (active testing disabled)")
        return JSON.generate(blocked: true, reason: "active_testing_disabled")
      end
      result = @requester.request(method: input["method"], url: input["url"], source_id: "areq-#{id}")
      emit("http_request", "http_request #{input['method']} #{input['url']} -> #{result[:blocked] ? "blocked" : result[:status]}")
      JSON.generate(result)
    end

    def emit(name, detail)
      kind = name.start_with?("rag_") ? "mcp_call" : "hook_fire"
      @events.call(kind: kind, name: name, detail: detail)
    end
  end
end
