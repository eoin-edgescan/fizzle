# frozen_string_literal: true
require "json"
require "mcp/weasel_client"

RSpec.describe Mcp::WeaselClient do
  let(:sent) { [] }
  # Fake transport: capture the outbound frame, reply with a wrapped payload.
  let(:http) do
    ->(json) do
      sent << JSON.parse(json)
      JSON.generate(jsonrpc: "2.0", id: 1,
                    result: { content: [{ type: "text", text: JSON.generate(status: 200, request_id: 9) }] })
    end
  end
  subject(:client) { described_class.new(base_url: "http://weasel.test/mcp", token: "t", http: http) }

  it "sends a tools/call frame binding scan_id and returns the parsed payload" do
    result = client.request(scan_id: "scan-1", method: "GET", url: "http://target/users/1")

    expect(result).to eq("status" => 200, "request_id" => 9)
    frame = sent.first
    expect(frame["method"]).to eq("tools/call")
    expect(frame.dig("params", "name")).to eq("weasel_request")
    expect(frame.dig("params", "arguments")).to include("scan_id" => "scan-1", "url" => "http://target/users/1")
  end

  it "raises when the server returns a JSON-RPC protocol error" do
    erroring = ->(_json) { JSON.generate(jsonrpc: "2.0", id: 1, error: { code: -32_601, message: "unknown tool" }) }
    client = described_class.new(base_url: "http://weasel.test/mcp", token: "t", http: erroring)

    expect { client.request(scan_id: "s", method: "GET", url: "http://t/") }
      .to raise_error(/Weasel MCP error/)
  end

  it "raises a labelled error instead of returning the body when the default transport gets a non-2xx" do
    # No HTTP stubbing library is in the Gemfile, so exercise the status-check
    # logic directly against a Net::HTTPResponse built without a socket -- this
    # is the same object `Net::HTTP#request` would hand `post_over_net_http`.
    response = Net::HTTPUnauthorized.new("1.1", "401", "Unauthorized")
    response.instance_variable_set(:@read, true)
    response.instance_variable_set(:@body, "bad or rotated token")

    expect { client.send(:raw_body_or_raise, response) }
      .to raise_error(/Weasel MCP HTTP 401: bad or rotated token/)
  end

  it "sends a weasel_report_vulnerability tools/call frame and returns the payload" do
    sent = []
    http = ->(json) do
      sent << JSON.parse(json)
      JSON.generate(jsonrpc: "2.0", id: 1,
                    result: { content: [{ type: "text", text: JSON.generate(vulnerability_id: 7, deduped: false) }] })
    end
    client = described_class.new(base_url: "http://weasel.test/mcp", token: "t", http: http)

    result = client.report_vulnerability(scan_id: "s1", title: "IDOR", detail: "d", request_ids: [3, 4])

    expect(result).to eq("vulnerability_id" => 7, "deduped" => false)
    frame = sent.first
    expect(frame.dig("params", "name")).to eq("weasel_report_vulnerability")
    expect(frame.dig("params", "arguments")).to include("scan_id" => "s1", "request_ids" => [3, 4], "title" => "IDOR")
  end
end
