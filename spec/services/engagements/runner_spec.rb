# frozen_string_literal: true

require "rails_helper"
require "rag/engagement_store"
require "ingestion/scope_policy"

RSpec.describe Engagements::Runner do
  let(:engagement) { Engagement.create!(scan_id: "scan-1", target: "https://t/", objective: "find IDOR") }
  let(:store) { Rag::EngagementStore.new.tap { |s| s.create_engagement(scan_id: "scan-1") } }
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["https://t/"]) }

  # A fake LLM: planner reasons; recon writes a finding via rag_write; finalise reports.
  let(:llm) { FakeLlm.new }

  class FakeLlm
    Resp = Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)
    def initialize = @turn = 0
    def respond(system:, messages:, tools:)
      @turn += 1
      if system.include?("Recon") && @turn == 2
        Resp.new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
                 tool_calls: [{ id: "c1", name: "rag_write", input: { "kind" => "finding", "body" => "IDOR on /orders" } }])
      else
        Resp.new(text: "report body", thinking: "", assistant_message_param: { role: "assistant", content: [] },
                 tool_calls: [])
      end
    end
  end

  it "runs ingest -> planner -> recon -> finalise and writes a report" do
    seeder = double(seed: :seeded)
    importer = double(import_available: 1)

    described_class.new(engagement: engagement, llm: llm, store: store,
                        seeder: seeder, importer: importer, scope_policy: scope).call

    expect(engagement.reload.status).to eq("completed")
    expect(engagement.report_html).to eq("report body")
    expect(engagement.agent_runs.pluck(:role)).to include("planner", "recon", "finalise")
    expect(store.search("IDOR").map { |r| r[:entity] }).to include("record")
  end

  it "generates a report pdf on success" do
    seeder = double(seed: :seeded)
    importer = double(import_available: 1)

    described_class.new(engagement: engagement, llm: llm, store: store,
                        seeder: seeder, importer: importer, scope_policy: scope).call

    expect(engagement.reload.report_pdf_path).to be_present
    expect(File.exist?(engagement.report_pdf_path)).to be(true)
  ensure
    FileUtils.rm_f(engagement.reload.report_pdf_path) if engagement.reload.report_pdf_path
  end

  it "stops and marks the engagement cancelled when a stop is requested mid-run" do
    seeder = double(seed: :seeded)
    importer = double(import_available: 1)
    eng = engagement
    turn = 0
    stopping_llm = Object.new
    stopping_llm.define_singleton_method(:respond) do |system:, messages:, tools:|
      turn += 1
      Engagement.where(id: eng.id).update_all(status: "cancelling") if turn == 1 # user clicks Stop mid-planner
      Struct.new(:text, :thinking, :tool_calls, :assistant_message_param, keyword_init: true)
            .new(text: "", thinking: "", assistant_message_param: { role: "assistant", content: [] },
                 tool_calls: [{ id: "c#{turn}", name: "noop", input: {} }])
    end

    described_class.new(engagement: eng, llm: stopping_llm, store: store,
                        seeder: seeder, importer: importer, scope_policy: scope).call

    expect(eng.reload.status).to eq("cancelled")
    expect(eng.agent_runs.pluck(:role)).to eq(["planner"]) # recon/finalise never ran
    expect(eng.agent_runs.where(status: "cancelled")).to be_present
    expect(eng.events.where(name: "cancelled")).to be_present
  end

  it "runs recon with active testing and binds scan_id when a weasel client is present" do
    seeder = double(seed: :seeded)
    importer = double(import_available: 1)
    weasel = instance_double("Mcp::WeaselClient")
    captured = nil
    allow(Agents::ToolExecutor).to receive(:new).and_wrap_original do |orig, **kwargs|
      captured = kwargs if kwargs[:producer] == "recon"
      orig.call(**kwargs)
    end

    described_class.new(engagement: engagement, llm: llm, store: store, seeder: seeder,
                        importer: importer, scope_policy: scope, weasel: weasel).call

    expect(captured[:weasel]).to eq(weasel)
    expect(captured[:scan_id]).to eq(engagement.scan_id)
  end
end
