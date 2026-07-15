# frozen_string_literal: true

require "json"

module Agents
  # Wires the engagement's tools for one agent: the RAG MCP tools (the only door
  # to source data) and, when active testing is enabled, weasel_request routed
  # through the Weasel MCP client. Emits a UI event per call. `producer` tags
  # rag_write.
  class ToolExecutor
    RAG_TOOLS = %w[rag_search rag_get rag_write rag_hydrate].freeze

    def initialize(rag:, producer:, events:, weasel: nil, scan_id: nil)
      @rag = rag
      @producer = producer
      @events = events
      @weasel = weasel
      @scan_id = scan_id
    end

    def call(name:, input:, id: nil)
      dispatch(name, input.transform_keys(&:to_s))
    rescue StandardError => e
      # A malformed tool call must not abort the engagement — return the error to
      # the model as a tool result so the agent can correct and retry.
      emit("tool_error", "#{name} failed: #{e.message}")
      "error: #{e.message}"
    end

    def dispatch(name, input)
      case name.to_s
      when "rag_search" then rag_search(input)
      when "rag_get"    then rag_get(input)
      when "rag_write"  then rag_write(input)
      when "rag_hydrate" then rag_hydrate(input)
      when "weasel_request" then weasel_request(input)
      when "weasel_report_vulnerability" then weasel_report_vulnerability(input)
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
        specs << tool("weasel_request",
                      "Send a live HTTP request through Weasel (auth, cookies, anti-CSRF, throttle). " \
                      "Persists a citable Request/Response; only in-scope hosts are allowed.",
                      { method: { type: "string" }, url: { type: "string" },
                        headers: { type: "array", items: {
                          type: "object", properties: { name: { type: "string" }, value: { type: "string" } }
                        } },
                        body: { type: "string" } },
                      %w[method url])
        specs << tool("weasel_report_vulnerability",
                      "Record a CONFIRMED finding as a Weasel vulnerability. Requires request_ids " \
                      "from weasel_request as evidence; put suggested severity in the detail. " \
                      "Pass finding_record_id (from rag_write) to link the RAG record to the vulnerability.",
                      { title: { type: "string" }, detail: { type: "string" },
                        request_ids: { type: "array", items: { type: "integer" } },
                        finding_record_id: { type: "integer" } },
                      %w[title detail request_ids])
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

    def weasel_request(input)
      unless @weasel
        emit("weasel_request", "weasel_request blocked (active testing disabled)")
        return JSON.generate(blocked: true, reason: "active_testing_disabled")
      end
      result = @weasel.request(scan_id: @scan_id, method: input["method"], url: input["url"],
                               headers: input["headers"] || [], body: input["body"])
      emit("weasel_request", "#{input['method']} #{input['url']} -> #{result['status'] || result['error']}")
      JSON.generate(result)
    end

    def weasel_report_vulnerability(input)
      unless @weasel
        emit("weasel_report_vulnerability", "weasel_report_vulnerability blocked (active testing disabled)")
        return JSON.generate(blocked: true, reason: "active_testing_disabled")
      end
      result = @weasel.report_vulnerability(
        scan_id: @scan_id, title: input["title"], detail: input["detail"],
        request_ids: input["request_ids"] || [], finding_key: input["finding_record_id"]&.to_s
      )
      emit("weasel_report_vulnerability", "#{input['title']} -> #{result['vulnerability_id'] || result['error']}")

      record_id = input["finding_record_id"]
      if record_id && result["vulnerability_id"]
        begin
          @rag.link_finding(record_id: record_id, weasel_vulnerability_id: result["vulnerability_id"])
        rescue StandardError => e
          emit("weasel_report_vulnerability", "link to finding ##{record_id} failed: #{e.message}")
        end
      end

      JSON.generate(result)
    end

    def emit(name, detail)
      kind = name.start_with?("rag_") || name.start_with?("weasel_") ? "mcp_call" : "hook_fire"
      @events.call(kind: kind, name: name, detail: detail)
    end
  end
end
