# frozen_string_literal: true

require "sqlite3"
require "time"

module Rag
  # One isolated SQLite + FTS5 database per engagement (spec §5). Raw SQLite3,
  # not ActiveRecord, so it stays a distinct store the RAG MCP server owns.
  #
  # Two-level surface model: a canonical `surface` groups
  # (method, route_pattern, param_shape); exact `observation`s retain every
  # variant and are never collapsed. Provenance is explicit relational links
  # (citation, finding_link), never embedded JSON.
  class EngagementStore
    SCHEMA_VERSION = 1
    RECORD_KINDS = %w[hypothesis reasoning finding summary plan].freeze
    EngagementExists = Class.new(StandardError)

    def initialize(path = ":memory:")
      @db = SQLite3::Database.new(path)
      @db.execute("PRAGMA foreign_keys = ON")
      setup_schema
    end

    # --- engagement -------------------------------------------------------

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

    # --- canonical surface ------------------------------------------------

    def upsert_surface(method:, route_pattern:, param_shape: "", scope_status: "in_scope")
      now = Time.now.utc.iso8601
      existing = @db.get_first_value(
        "SELECT id FROM surface WHERE method = ? AND route_pattern = ? AND param_shape = ?",
        [method, route_pattern, param_shape]
      )
      if existing
        @db.execute("UPDATE surface SET last_seen_at = ? WHERE id = ?", [now, existing])
        return existing
      end
      @db.execute(
        "INSERT INTO surface (method, route_pattern, param_shape, scope_status, first_seen_at, last_seen_at) " \
        "VALUES (?, ?, ?, ?, ?, ?)",
        [method, route_pattern, param_shape, scope_status, now, now]
      )
      @db.last_insert_row_id
    end

    def surface_count
      @db.get_first_value("SELECT COUNT(*) FROM surface")
    end

    # --- exact observation (revision-guarded) -----------------------------

    def upsert_observation(source:, source_type:, source_id:, source_revision:,
                           surface_id:, url:, method:, status: nil,
                           content_type: nil, text: nil, observed_at: nil)
      existing = @db.get_first_row(
        "SELECT id, source_revision FROM observation WHERE source = ? AND source_type = ? AND source_id = ?",
        [source, source_type, source_id]
      )
      if existing
        id, stored_revision = existing
        return id if source_revision <= stored_revision

        @db.execute(
          "UPDATE observation SET source_revision = ?, surface_id = ?, url = ?, method = ?, " \
          "status = ?, content_type = ?, text = ?, observed_at = ? WHERE id = ?",
          [source_revision, surface_id, url, method, status, content_type, text, observed_at, id]
        )
        reindex_observation(id, text)
        return id
      end
      @db.execute(
        "INSERT INTO observation (surface_id, source, source_type, source_id, source_revision, " \
        "url, method, status, content_type, text, observed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [surface_id, source, source_type, source_id, source_revision,
         url, method, status, content_type, text, observed_at]
      )
      id = @db.last_insert_row_id
      reindex_observation(id, text)
      id
    end

    def get_observation(id)
      row = @db.get_first_row(
        "SELECT id, surface_id, source, source_type, source_id, source_revision, " \
        "url, method, status, content_type, text, observed_at FROM observation WHERE id = ?",
        [id]
      )
      return nil unless row

      { id: row[0], surface_id: row[1], source: row[2], source_type: row[3], source_id: row[4],
        source_revision: row[5], url: row[6], method: row[7], status: row[8],
        content_type: row[9], text: row[10], observed_at: row[11] }
    end

    # Fill in content fetched on demand (seam ③ live hydration). Only non-nil
    # arguments overwrite; a text change reindexes FTS so it becomes searchable.
    def merge_observation_content(id, text: nil, content_type: nil, status: nil)
      current = get_observation(id)
      return nil unless current

      new_text = text.nil? ? current[:text] : text
      @db.execute(
        "UPDATE observation SET text = ?, content_type = ?, status = ? WHERE id = ?",
        [new_text,
         content_type.nil? ? current[:content_type] : content_type,
         status.nil? ? current[:status] : status,
         id]
      )
      reindex_observation(id, new_text)
      get_observation(id)
    end

    # --- ingestion cursor + seed state ------------------------------------

    def last_cursor(source)
      @db.get_first_value("SELECT cursor FROM ingestion_cursor WHERE source = ?", [source])
    end

    def commit_cursor(source, cursor)
      upsert_cursor_row(source) do
        @db.execute("UPDATE ingestion_cursor SET cursor = ?, updated_at = ? WHERE source = ?",
                    [cursor, now_iso, source])
      end
    end

    def seed_complete?(source)
      @db.get_first_value("SELECT seed_complete FROM ingestion_cursor WHERE source = ?", [source]).to_i == 1
    end

    def mark_seed_complete(source)
      upsert_cursor_row(source) do
        @db.execute("UPDATE ingestion_cursor SET seed_complete = 1, updated_at = ? WHERE source = ?",
                    [now_iso, source])
      end
    end

    # --- agent records + citation edge ------------------------------------

    def write_record(kind:, producer:, body:, cites_observations: [], cites_records: [])
      raise ArgumentError, "unknown kind: #{kind}" unless RECORD_KINDS.include?(kind)

      @db.execute(
        "INSERT INTO rag_record (kind, producer, body, created_at) VALUES (?, ?, ?, ?)",
        [kind, producer, body, Time.now.utc.iso8601]
      )
      id = @db.last_insert_row_id
      @db.execute("INSERT INTO record_fts (rowid, body) VALUES (?, ?)", [id, body])
      Array(cites_observations).each do |obs_id|
        @db.execute("INSERT INTO citation (from_record_id, to_observation_id) VALUES (?, ?)", [id, obs_id])
      end
      Array(cites_records).each do |rec_id|
        @db.execute("INSERT INTO citation (from_record_id, to_record_id) VALUES (?, ?)", [id, rec_id])
      end
      id
    end

    def get_record(id)
      row = @db.get_first_row(
        "SELECT id, kind, producer, body, created_at FROM rag_record WHERE id = ?", [id]
      )
      row && { id: row[0], kind: row[1], producer: row[2], body: row[3], created_at: row[4] }
    end

    def cited_observations(record_id)
      @db.execute(
        "SELECT o.id FROM citation c JOIN observation o ON o.id = c.to_observation_id " \
        "WHERE c.from_record_id = ? AND c.to_observation_id IS NOT NULL",
        [record_id]
      ).flatten.map { |obs_id| get_observation(obs_id) }
    end

    # --- FTS5 search ------------------------------------------------------

    def search(query, kind: nil, source: nil, method: nil)
      return [] if query.to_s.strip.empty?

      results = []

      unless kind # observations have no kind; a kind filter excludes them
        obs_sql = +"SELECT o.id, o.text FROM observation_fts f JOIN observation o ON o.id = f.rowid " \
                   "WHERE observation_fts MATCH ?"
        obs_params = [fts_quote(query)]
        if source
          obs_sql << " AND o.source = ?"
          obs_params << source
        end
        if method
          obs_sql << " AND o.method = ?"
          obs_params << method
        end
        obs_sql << " ORDER BY rank"
        @db.execute(obs_sql, obs_params).each do |row|
          results << { id: row[0], entity: "observation", kind: nil, text: row[1] }
        end
      end

      unless source || method # source/method are observation-only filters
        rec_sql = +"SELECT r.id, r.kind, r.body FROM record_fts f JOIN rag_record r ON r.id = f.rowid " \
                   "WHERE record_fts MATCH ?"
        rec_params = [fts_quote(query)]
        if kind
          rec_sql << " AND r.kind = ?"
          rec_params << kind
        end
        rec_sql << " ORDER BY rank"
        @db.execute(rec_sql, rec_params).each do |row|
          results << { id: row[0], entity: "record", kind: row[1], text: row[2] }
        end
      end

      results
    end

    # --- imported source findings + finding links -------------------------

    def import_source_finding(source:, source_type:, source_id:, definition:, state:, cites_observations: [])
      existing = @db.get_first_value(
        "SELECT id FROM source_finding WHERE source = ? AND source_type = ? AND source_id = ?",
        [source, source_type, source_id]
      )
      if existing
        @db.execute("UPDATE source_finding SET definition = ?, state = ? WHERE id = ?",
                    [definition, state, existing])
        return existing
      end
      @db.execute(
        "INSERT INTO source_finding (source, source_type, source_id, definition, state) VALUES (?, ?, ?, ?, ?)",
        [source, source_type, source_id, definition, state]
      )
      @db.last_insert_row_id
    end

    def source_finding_count
      @db.get_first_value("SELECT COUNT(*) FROM source_finding")
    end

    def link_finding(record_id:, weasel_vulnerability_id: nil, external_finding_id: nil)
      present = [weasel_vulnerability_id, external_finding_id].compact
      raise ArgumentError, "exactly one link target required" unless present.size == 1

      # Idempotent: re-reporting the same finding must not accumulate duplicate
      # link rows. Compare on string form (weasel_vulnerability_id is a TEXT column).
      existing = @db.get_first_value(
        "SELECT id FROM finding_link WHERE record_id = ? AND " \
        "IFNULL(weasel_vulnerability_id, '') = ? AND IFNULL(external_finding_id, '') = ?",
        [record_id, weasel_vulnerability_id.to_s, external_finding_id.to_s]
      )
      return existing if existing

      @db.execute(
        "INSERT INTO finding_link (record_id, weasel_vulnerability_id, external_finding_id) VALUES (?, ?, ?)",
        [record_id, weasel_vulnerability_id, external_finding_id]
      )
      @db.last_insert_row_id
    end

    def finding_links(record_id)
      @db.execute(
        "SELECT weasel_vulnerability_id, external_finding_id FROM finding_link WHERE record_id = ?",
        [record_id]
      ).map { |row| { weasel_vulnerability_id: row[0], external_finding_id: row[1] } }
    end

    private

    # FTS5 barewords may only contain [A-Za-z0-9_]; anything else is parsed as
    # query syntax and raises. Agent/LLM queries are arbitrary text, so wrap the
    # whole query as one quoted FTS5 string (doubling embedded quotes) — matched
    # literally as a phrase, never as syntax. https://www.sqlite.org/fts5.html
    def fts_quote(query)
      %("#{query.to_s.gsub('"', '""')}")
    end

    def now_iso
      Time.now.utc.iso8601
    end

    def upsert_cursor_row(source)
      unless @db.get_first_value("SELECT 1 FROM ingestion_cursor WHERE source = ?", [source])
        @db.execute("INSERT INTO ingestion_cursor (source, updated_at) VALUES (?, ?)", [source, now_iso])
      end
      yield
    end

    def reindex_observation(id, text)
      @db.execute("DELETE FROM observation_fts WHERE rowid = ?", [id])
      @db.execute("INSERT INTO observation_fts (rowid, text) VALUES (?, ?)", [id, text.to_s]) if text
    end

    def setup_schema
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS engagement (
          scan_id        TEXT NOT NULL,
          status         TEXT NOT NULL DEFAULT 'pending',
          schema_version INTEGER NOT NULL,
          created_at     TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS surface (
          id            INTEGER PRIMARY KEY AUTOINCREMENT,
          method        TEXT NOT NULL,
          route_pattern TEXT NOT NULL,
          param_shape   TEXT NOT NULL DEFAULT '',
          scope_status  TEXT NOT NULL DEFAULT 'in_scope',
          first_seen_at TEXT NOT NULL,
          last_seen_at  TEXT NOT NULL,
          UNIQUE (method, route_pattern, param_shape)
        );
        CREATE TABLE IF NOT EXISTS observation (
          id              INTEGER PRIMARY KEY AUTOINCREMENT,
          surface_id      INTEGER NOT NULL REFERENCES surface(id),
          source          TEXT NOT NULL,
          source_type     TEXT NOT NULL,
          source_id       TEXT NOT NULL,
          source_revision INTEGER NOT NULL DEFAULT 0,
          url             TEXT NOT NULL,
          method          TEXT NOT NULL,
          status          INTEGER,
          content_type    TEXT,
          text            TEXT,
          observed_at     TEXT,
          UNIQUE (source, source_type, source_id)
        );
        CREATE TABLE IF NOT EXISTS rag_record (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          kind       TEXT NOT NULL,
          producer   TEXT NOT NULL,
          body       TEXT NOT NULL,
          created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS citation (
          from_record_id    INTEGER NOT NULL REFERENCES rag_record(id),
          to_observation_id INTEGER REFERENCES observation(id),
          to_record_id      INTEGER REFERENCES rag_record(id)
        );
        CREATE TABLE IF NOT EXISTS source_finding (
          id          INTEGER PRIMARY KEY AUTOINCREMENT,
          source      TEXT NOT NULL,
          source_type TEXT NOT NULL,
          source_id   TEXT NOT NULL,
          definition  TEXT,
          state       TEXT,
          UNIQUE (source, source_type, source_id)
        );
        CREATE TABLE IF NOT EXISTS finding_link (
          id                      INTEGER PRIMARY KEY AUTOINCREMENT,
          record_id               INTEGER NOT NULL REFERENCES rag_record(id),
          weasel_vulnerability_id TEXT,
          external_finding_id     TEXT
        );
        CREATE TABLE IF NOT EXISTS ingestion_cursor (
          source        TEXT PRIMARY KEY,
          cursor        TEXT,
          seed_complete INTEGER NOT NULL DEFAULT 0,
          updated_at    TEXT
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS observation_fts USING fts5(text);
        CREATE VIRTUAL TABLE IF NOT EXISTS record_fts USING fts5(body);
      SQL
    end
  end
end
