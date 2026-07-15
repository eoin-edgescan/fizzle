# frozen_string_literal: true

require "rails_helper"
require "rag/engagement_store"
require "mcp/rag_server"
require "mcp/rag_agent_client"

RSpec.describe Agents::ToolExecutor do
  let(:store) do
    s = Rag::EngagementStore.new
    s.create_engagement(scan_id: "scan-1")
    s
  end
  let(:rag) { Mcp::RagAgentClient.new(Mcp::RagServer.build(store)) }
  let(:events) { [] }
  let(:executor) do
    described_class.new(rag: rag, producer: "recon",
                        events: ->(kind:, name:, detail:) { events << [kind, name] })
  end

  # Fake weasel client: records calls, returns a canned payload.
  let(:weasel_calls) { [] }
  let(:weasel) do
    calls = weasel_calls
    Object.new.tap do |w|
      w.define_singleton_method(:request) do |scan_id:, method:, url:, headers: [], body: nil, max_body_bytes: 8192|
        calls << { scan_id: scan_id, method: method, url: url }
        { "status" => 200, "request_id" => 9, "response_id" => 10 }
      end
    end
  end

  it "writes a finding through rag_write and emits an event" do
    out = executor.call(name: "rag_write", input: { "kind" => "finding", "body" => "IDOR" }, id: "1")

    expect(JSON.parse(out)).to have_key("id")
    expect(events).to include(["mcp_call", "rag_write"])
  end

  it "searches through rag_search" do
    executor.call(name: "rag_write", input: { "kind" => "hypothesis", "body" => "idor on orders" }, id: "1")

    out = executor.call(name: "rag_search", input: { "query" => "idor" }, id: "2")

    expect(JSON.parse(out).map { |r| r["entity"] }).to include("record")
  end

  it "sends weasel_request through the client, binding the engagement scan_id" do
    executor = described_class.new(rag: rag, producer: "recon", scan_id: "scan-77", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })
    out = executor.call(name: "weasel_request", input: { "method" => "GET", "url" => "http://t/users/1" }, id: "1")

    expect(JSON.parse(out)).to include("request_id" => 9)
    expect(weasel_calls.first).to include(scan_id: "scan-77", url: "http://t/users/1")
    expect(events).to include(["mcp_call", "weasel_request"])
  end

  it "reports blocked when weasel_request has no client (active testing disabled)" do
    out = executor.call(name: "weasel_request", input: { "method" => "GET", "url" => "http://t/" }, id: "3")
    expect(JSON.parse(out)).to include("blocked" => true)
  end

  it "advertises weasel_request in the tool schema only when active testing is on" do
    on = described_class.tool_specs(active_testing: true).map { |t| t[:name] }
    off = described_class.tool_specs(active_testing: false).map { |t| t[:name] }
    expect(on).to include("weasel_request")
    expect(off).not_to include("weasel_request")
  end

  it "reports a vulnerability through the weasel client, binding scan_id" do
    calls = []
    weasel = Object.new.tap do |w|
      w.define_singleton_method(:report_vulnerability) do |scan_id:, title:, detail:, request_ids:, finding_key: nil|
        calls << { scan_id: scan_id, title: title, request_ids: request_ids, finding_key: finding_key }
        { "vulnerability_id" => 12, "deduped" => false }
      end
    end
    executor = described_class.new(rag: rag, producer: "recon", scan_id: "scan-9", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })
    record_id = JSON.parse(
      executor.call(name: "rag_write", input: { "kind" => "finding", "body" => "IDOR" }, id: "0")
    )["id"]

    out = executor.call(name: "weasel_report_vulnerability",
                        input: { "title" => "IDOR", "detail" => "d", "request_ids" => [5],
                                 "finding_record_id" => record_id }, id: "1")

    expect(JSON.parse(out)).to include("vulnerability_id" => 12)
    expect(calls.first).to include(scan_id: "scan-9", request_ids: [5], finding_key: record_id.to_s)
    expect(events).to include(["mcp_call", "weasel_report_vulnerability"])
  end

  it "offers weasel_report_vulnerability only under active testing" do
    on = described_class.tool_specs(active_testing: true).map { |t| t[:name] }
    off = described_class.tool_specs(active_testing: false).map { |t| t[:name] }
    expect(on).to include("weasel_report_vulnerability")
    expect(off).not_to include("weasel_report_vulnerability")
  end

  it "links the finding record to its weasel vulnerability after a successful write-back" do
    link_calls = []
    rag_spy = Object.new.tap do |r|
      r.define_singleton_method(:link_finding) do |record_id:, weasel_vulnerability_id:|
        link_calls << { record_id: record_id, weasel_vulnerability_id: weasel_vulnerability_id }
      end
    end
    weasel = Object.new.tap do |w|
      w.define_singleton_method(:report_vulnerability) do |scan_id:, title:, detail:, request_ids:, finding_key: nil|
        { "vulnerability_id" => 42, "deduped" => false }
      end
    end
    executor = described_class.new(rag: rag_spy, producer: "recon", scan_id: "scan-9", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })

    executor.call(name: "weasel_report_vulnerability",
                  input: { "title" => "IDOR", "detail" => "d", "request_ids" => [5], "finding_record_id" => 7 },
                  id: "1")

    expect(link_calls).to eq([{ record_id: 7, weasel_vulnerability_id: 42 }])
  end

  it "skips linking when no finding_record_id is supplied" do
    link_calls = []
    rag_spy = Object.new.tap do |r|
      r.define_singleton_method(:link_finding) { |**args| link_calls << args }
    end
    weasel = Object.new.tap do |w|
      w.define_singleton_method(:report_vulnerability) do |scan_id:, title:, detail:, request_ids:, finding_key: nil|
        { "vulnerability_id" => 42, "deduped" => false }
      end
    end
    executor = described_class.new(rag: rag_spy, producer: "recon", scan_id: "scan-9", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })

    executor.call(name: "weasel_report_vulnerability",
                  input: { "title" => "IDOR", "detail" => "d", "request_ids" => [5] }, id: "1")

    expect(link_calls).to be_empty
  end

  it "still returns the created vulnerability when linking the finding record fails" do
    rag_spy = Object.new.tap do |r|
      r.define_singleton_method(:link_finding) do |record_id:, weasel_vulnerability_id:|
        raise "boom"
      end
    end
    weasel = Object.new.tap do |w|
      w.define_singleton_method(:report_vulnerability) do |scan_id:, title:, detail:, request_ids:, finding_key: nil|
        { "vulnerability_id" => 42, "deduped" => false }
      end
    end
    executor = described_class.new(rag: rag_spy, producer: "recon", scan_id: "scan-9", weasel: weasel,
                                   events: ->(kind:, name:, detail:) { events << [kind, name] })

    out = executor.call(name: "weasel_report_vulnerability",
                        input: { "title" => "IDOR", "detail" => "d", "request_ids" => [5],
                                 "finding_record_id" => 7 }, id: "1")

    expect(JSON.parse(out)).to include("vulnerability_id" => 42)
    expect(out).not_to match(/\Aerror:/)
  end

  it "returns a recoverable error string when a tool call fails instead of raising" do
    out = executor.call(name: "rag_write", input: { "kind" => "bogus", "body" => "x" }, id: "4")

    expect(out).to match(/error/i)
    expect(out).to include("bogus")
  end

  it "advertises the valid rag_write kinds in the tool schema" do
    spec = described_class.tool_specs(active_testing: false).find { |t| t[:name] == "rag_write" }

    expect(spec[:input_schema][:properties][:kind][:enum]).to include("finding", "plan")
  end
end
