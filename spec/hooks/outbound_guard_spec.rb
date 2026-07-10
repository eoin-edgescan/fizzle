# frozen_string_literal: true

require "ingestion/scope_policy"
require "http/throttle"
require "hooks/outbound_guard"

RSpec.describe Hooks::OutboundGuard do
  let(:scope) { Ingestion::ScopePolicy.new(prefixes: ["http://target.example/"]) }

  def guard(**overrides)
    described_class.new(scope_policy: scope, allowed_methods: %w[GET POST], **overrides)
  end

  it "allows an in-scope request with an allowed method" do
    expect(guard.check(method: "GET", url: "http://target.example/users/1")).to include(allowed: true, reason: nil)
  end

  it "blocks an out-of-scope host before sending" do
    result = guard.check(method: "GET", url: "http://other.example/admin")

    expect(result).to include(allowed: false, reason: "out_of_scope")
  end

  it "blocks a disallowed method" do
    result = guard.check(method: "DELETE", url: "http://target.example/users/1")

    expect(result).to include(allowed: false, reason: "method_not_allowed")
  end

  it "fails closed on an unparseable url" do
    result = guard.check(method: "GET", url: nil)

    expect(result).to include(allowed: false, reason: "unparseable")
  end

  it "applies throttle delay via the injected sleeper when allowed" do
    slept = []
    g = guard(throttle: Http::Throttle.new(min_interval_seconds: 2.0),
              sleeper: ->(s) { slept << s }, clock: -> { 100.0 })

    g.check(method: "GET", url: "http://target.example/a")
    g.check(method: "GET", url: "http://target.example/b")

    expect(slept).to eq([2.0])
  end
end
