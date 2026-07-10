# frozen_string_literal: true

require "http/throttle"

RSpec.describe Http::Throttle do
  subject(:throttle) { described_class.new(min_interval_seconds: 2.0) }

  it "does not delay the first request to a host" do
    expect(throttle.delay_for("a.example", now: 100.0)).to eq(0.0)
  end

  it "spaces successive requests to the same host by the interval" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("a.example", now: 100.0)).to eq(2.0)
    expect(throttle.delay_for("a.example", now: 100.0)).to eq(4.0)
  end

  it "throttles hosts independently" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("b.example", now: 100.0)).to eq(0.0)
  end

  it "does not delay once enough time has elapsed" do
    throttle.delay_for("a.example", now: 100.0)

    expect(throttle.delay_for("a.example", now: 103.0)).to eq(0.0)
  end
end
