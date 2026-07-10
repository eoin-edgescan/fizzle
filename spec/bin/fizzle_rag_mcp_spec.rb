# frozen_string_literal: true

require "open3"
require "json"

RSpec.describe "bin/fizzle-rag-mcp" do
  it "responds to a tools/list request over stdio" do
    bin = File.expand_path("../../bin/fizzle-rag-mcp", __dir__)
    request = JSON.generate(jsonrpc: "2.0", id: 1, method: "tools/list", params: {})

    out, _err, status = Open3.capture3("ruby", bin, stdin_data: "#{request}\n")

    response = JSON.parse(out.lines.first)
    tool_names = response.dig("result", "tools").map { |t| t["name"] }
    expect(tool_names).to include("rag_search", "rag_get", "rag_write", "rag_hydrate")
    expect(status).to be_success
  end
end
