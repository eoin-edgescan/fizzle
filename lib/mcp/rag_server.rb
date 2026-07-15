# frozen_string_literal: true

require "mcp"
require "json"

module Mcp
  # The only agent-facing interface to engagement source data (spec §3, §6). The
  # store is closed over, so the same builder serves an in-process transport (the
  # harness path, via RagAgentClient) or a standalone stdio server
  # (bin/fizzle-rag-mcp). `hydrator` backs rag_hydrate (seam ③); nil disables it.
  module RagServer
    DESCRIPTIONS = {
      "rag_search" => "FTS5 search over engagement observations and agent records. " \
                      "Optional filters: kind, source, method.",
      "rag_get" => "Fetch one observation or record by entity and id.",
      "rag_write" => "Store an agent hypothesis/reasoning/finding/summary; cite the " \
                     "observations and records it was derived from. Returns its id.",
      "rag_hydrate" => "Fetch full content for an observation whose body was omitted, " \
                       "from Weasel by stable source id, persisting it before returning."
    }.freeze

    def self.tool_descriptions
      DESCRIPTIONS.map { |name, description| { name: name, description: description } }
    end

    def self.build(store, hydrator: nil, name: "fizzle-rag", version: "0.1.0")
      server = MCP::Server.new(name: name, version: version)

      # Tool blocks run with their own `self`, so capture the JSON wrapper as a
      # closure-local rather than calling a module method by bareword.
      text_response = ->(value) { MCP::Tool::Response.new([{ type: "text", text: JSON.generate(value) }]) }

      server.define_tool(
        name: "rag_search",
        description: DESCRIPTIONS.fetch("rag_search"),
        input_schema: {
          properties: {
            query: { type: "string" },
            kind: { type: "string" },
            source: { type: "string" },
            method: { type: "string" }
          },
          required: %w[query]
        }
      ) do |server_context:, **args|
        results = store.search(args[:query], kind: args[:kind], source: args[:source], method: args[:method])
        text_response.call(results)
      end

      server.define_tool(
        name: "rag_get",
        description: DESCRIPTIONS.fetch("rag_get"),
        input_schema: {
          properties: {
            entity: { type: "string", enum: %w[observation record] },
            id: { type: "integer" }
          },
          required: %w[entity id]
        }
      ) do |server_context:, **args|
        value = args[:entity] == "observation" ? store.get_observation(args[:id]) : store.get_record(args[:id])
        text_response.call(value)
      end

      server.define_tool(
        name: "rag_write",
        description: DESCRIPTIONS.fetch("rag_write"),
        input_schema: {
          properties: {
            kind: { type: "string" },
            producer: { type: "string" },
            body: { type: "string" },
            cites_observations: { type: "array", items: { type: "integer" } },
            cites_records: { type: "array", items: { type: "integer" } }
          },
          required: %w[kind producer body]
        }
      ) do |server_context:, **args|
        id = store.write_record(
          kind: args[:kind], producer: args[:producer], body: args[:body],
          cites_observations: args[:cites_observations] || [],
          cites_records: args[:cites_records] || []
        )
        text_response.call({ id: id })
      end

      server.define_tool(
        name: "rag_hydrate",
        description: DESCRIPTIONS.fetch("rag_hydrate"),
        input_schema: {
          properties: { observation_id: { type: "integer" } },
          required: %w[observation_id]
        }
      ) do |server_context:, **args|
        if hydrator.nil?
          text_response.call({ error: "hydration unavailable" })
        else
          obs = store.get_observation(args[:observation_id])
          if obs.nil?
            text_response.call({ error: "unknown observation" })
          else
            fetched = hydrator.call(source: obs[:source], source_type: obs[:source_type], source_id: obs[:source_id])
            if fetched.nil?
              text_response.call(obs)
            else
              merged = store.merge_observation_content(
                args[:observation_id],
                text: fetched[:text], content_type: fetched[:content_type], status: fetched[:status]
              )
              text_response.call(merged)
            end
          end
        end
      end

      # Internal only — used by ToolExecutor to link a finding record to the
      # Weasel vulnerability it was written to. Not in DESCRIPTIONS/tool_descriptions
      # or offered to the agent.
      server.define_tool(
        name: "rag_link_finding",
        description: "Link an agent finding record to the Weasel vulnerability it was written to.",
        input_schema: {
          properties: { record_id: { type: "integer" }, weasel_vulnerability_id: { type: "integer" } },
          required: %w[record_id weasel_vulnerability_id]
        }
      ) do |server_context:, **args|
        store.link_finding(record_id: args[:record_id], weasel_vulnerability_id: args[:weasel_vulnerability_id])
        text_response.call({ ok: true })
      end

      server
    end
  end
end
