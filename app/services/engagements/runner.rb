# frozen_string_literal: true

module Engagements
  # Conducts one engagement: ingest source data into the RAG, then run the
  # Planner, Recon, and Finalise agents over it, persisting an AgentRun per agent
  # and an Event per tool call. All collaborators are injected so the flow is
  # tested without the network or a real key.
  class Runner
    def initialize(engagement:, llm:, store:, seeder:, importer:, scope_policy:, weasel: nil)
      @engagement = engagement
      @llm = llm
      @store = store
      @seeder = seeder
      @importer = importer
      @scope = scope_policy
      @weasel = weasel
      @rag = Mcp::RagAgentClient.new(Mcp::RagServer.build(@store))
    end

    def call
      @engagement.update!(status: "running")
      ingest
      run_agent("planner", :planner, active_testing: false)
      run_agent("recon", :recon, active_testing: !@weasel.nil?)
      report = run_agent("finalise", :finalise, active_testing: false)
      @engagement.update!(status: "completed", report_html: report.text)
      generate_pdf(report.text)
      @engagement
    rescue Agents::Runner::Cancelled
      cancel!
      @engagement
    rescue StandardError
      @engagement.update!(status: "failed")
      raise
    end

    private

    def ingest
      @seeder.seed
      @importer.import_available
      record_event(kind: "agent", name: "ingest", detail: "seed + import complete", agent_run: nil)
    end

    def run_agent(role, template, active_testing:)
      rendered = Agents::Templates.render(template, target: @engagement.target, objective: @engagement.objective.to_s)
      run = create_run(role)
      executor = Agents::ToolExecutor.new(rag: @rag, producer: role, events: event_sink(run),
                                          weasel: active_testing ? @weasel : nil,
                                          scan_id: @engagement.scan_id)
      result = Agents::Runner.new(llm: @llm, tool_executor: executor, cancelled: method(:cancel_requested?))
                             .run(system: rendered[:system], user_prompt: rendered[:user],
                                  tools: Agents::ToolExecutor.tool_specs(active_testing: active_testing))
      complete_run(run, result)
      result
    end

    # A stop is requested by flipping the engagement to `cancelling` (via the
    # controller). Checked fresh from the DB at each agent turn, so a click lands
    # even though the conductor holds the engagement on a background thread.
    def cancel_requested?
      Engagement.where(id: @engagement.id).pick(:status) == "cancelling"
    end

    # Halt cleanly: mark any in-flight agent run and the engagement cancelled,
    # preserving the partial runs/events already recorded.
    def cancel!
      @engagement.agent_runs.where(status: "running")
                 .find_each { |run| run.update!(status: "cancelled", finished_at: Time.current) }
      @engagement.update!(status: "cancelled")
      record_event(kind: "agent", name: "cancelled", detail: "engagement stopped by user", agent_run: nil)
    end

    # A PDF hiccup must never lose the report or fail the engagement.
    def generate_pdf(markdown)
      return if markdown.to_s.empty?

      path = Reports::Pdf.generate(engagement: @engagement, markdown: markdown)
      @engagement.update!(report_pdf_path: path)
    rescue StandardError => e
      Rails.logger.error("[fizzle] PDF generation failed for engagement #{@engagement.id}: #{e.class}: #{e.message}")
    end

    def create_run(role)
      @engagement.agent_runs.create!(role: role, name: role, status: "running", started_at: Time.current)
    end

    def complete_run(run, result)
      run.update!(reasoning: result.thinking.presence || "—", templated_output: result.text,
                  status: "completed", finished_at: Time.current)
    end

    def event_sink(run)
      ->(kind:, name:, detail:) { record_event(kind: kind, name: name, detail: detail, agent_run: run) }
    end

    def record_event(kind:, name:, detail:, agent_run:)
      @engagement.events.create!(kind: kind, name: name, detail: detail, agent_run: agent_run)
    end
  end
end
