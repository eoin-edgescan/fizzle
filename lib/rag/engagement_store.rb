# frozen_string_literal: true

require "sqlite3"
require "time"

module Rag
  # One isolated SQLite + FTS5 database per engagement (spec §5). Raw SQLite3,
  # not ActiveRecord, so it stays a distinct store the RAG MCP server owns.
  class EngagementStore
    SCHEMA_VERSION = 1
    EngagementExists = Class.new(StandardError)

    def initialize(path = ":memory:")
      @db = SQLite3::Database.new(path)
      @db.execute("PRAGMA foreign_keys = ON")
      setup_schema
    end

    def create_engagement(scan_id:)
      raise EngagementExists if engagement

      @db.execute(
        "INSERT INTO engagement (scan_id, status, schema_version, created_at) " \
        "VALUES (?, 'pending', ?, ?)",
        [scan_id, SCHEMA_VERSION, Time.now.utc.iso8601]
      )
      scan_id
    end

    def engagement
      row = @db.get_first_row(
        "SELECT scan_id, status, schema_version FROM engagement LIMIT 1"
      )
      row && { scan_id: row[0], status: row[1], schema_version: row[2] }
    end

    private

    def setup_schema
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS engagement (
          scan_id        TEXT NOT NULL,
          status         TEXT NOT NULL DEFAULT 'pending',
          schema_version INTEGER NOT NULL,
          created_at     TEXT NOT NULL
        );
      SQL
    end
  end
end
