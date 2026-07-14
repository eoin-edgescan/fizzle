# frozen_string_literal: true

require "fileutils"
require "rag/engagement_store"
require "ingestion/scope_policy"
require "ingestion/edgescan_seeder"
require "ingestion/weasel_importer"
require "mcp/weasel_client"

module Engagements
  # Kicks off an engagement (its own RAG file, real collaborators) on a background
  # thread so the caller returns immediately. The runner factory is injected so
  # the wiring is testable without threads, network, or a real key.
  class Launcher
    def self.call(engagement, runner_factory: method(:default_runner), async: true)
      work = lambda do
        ActiveRecord::Base.connection_pool.with_connection do
          runner_factory.call(engagement: engagement).call
        rescue StandardError => e
          Rails.logger.error("[fizzle] engagement #{engagement.id} failed: #{e.class}: #{e.message}")
          engagement.update(status: "failed")
        end
      end
      async ? Thread.new(&work) : work.call
    end

    def self.default_runner(engagement:)
      FileUtils.mkdir_p(Rails.root.join("tmp", "rag"))
      store = Rag::EngagementStore.new(Rails.root.join("tmp", "rag", "engagement_#{engagement.id}.sqlite3").to_s)
      store.create_engagement(scan_id: engagement.scan_id)
      scope = Ingestion::ScopePolicy.new(prefixes: [engagement.target])
      base_url = ENV.fetch("WEASEL_BASE_URL")
      weasel = weasel_mcp_client
      Runner.new(
        engagement: engagement, llm: Llm::Client.new, store: store, scope_policy: scope,
        weasel: weasel,
        seeder: Ingestion::EdgescanSeeder.new(store: store, client: edgescan_client, scope_policy: scope),
        importer: Ingestion::WeaselImporter.new(
          store: store, scope_policy: scope,
          pages: Weasel::ExportPages.new(base_url: base_url, scan_id: engagement.scan_id)
        )
      )
    end

    # The Weasel MCP client for active testing. Nil (active testing off) unless both
    # env vars are set, so an unconfigured environment degrades to snapshot-only recon.
    def self.weasel_mcp_client
      url = ENV["WEASEL_MCP_URL"]
      token = ENV["WEASEL_MCP_TOKEN"]
      return nil if url.to_s.empty? || token.to_s.empty?

      Mcp::WeaselClient.new(base_url: url, token: token)
    end

    # Edgescan seed source; a no-op client until the edge-cli MCP wrapper lands (Plan 7).
    def self.edgescan_client
      Struct.new(:noop).new.tap { |c| def c.sitemap = []; def c.findings = []; }
    end
  end
end
