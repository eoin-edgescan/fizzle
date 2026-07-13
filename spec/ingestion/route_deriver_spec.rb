# frozen_string_literal: true

require "ingestion/route_deriver"

RSpec.describe Ingestion::RouteDeriver do
  def derive(url) = described_class.derive(url)

  it "templates a numeric id segment" do
    result = derive("http://ex.com/users/123")

    expect(result[:route_pattern]).to eq("ex.com/users/{id}")
    expect(result[:param_shape]).to eq("path:seg2:id")
    expect(result[:canonical_url]).to eq("http://ex.com/users/123")
  end

  it "templates a uuid segment" do
    result = derive("https://ex.com/orders/550e8400-e29b-41d4-a716-446655440000")

    expect(result[:route_pattern]).to eq("ex.com/orders/{uuid}")
  end

  it "leaves slugs literal (conservative)" do
    expect(derive("http://ex.com/blog/my-post")[:route_pattern]).to eq("ex.com/blog/my-post")
  end

  it "drops the default port, fragment, and lowercases host" do
    result = derive("http://EX.com:80/a#frag")

    expect(result[:canonical_url]).to eq("http://ex.com/a")
  end

  it "sorts query params in the canonical url and shape" do
    result = derive("http://ex.com/s?b=2&a=1")

    expect(result[:canonical_url]).to eq("http://ex.com/s?a=1&b=2")
    expect(result[:param_shape]).to eq("query:a,b")
  end

  it "groups http and https of the same resource under one route pattern" do
    a = derive("http://ex.com/users/1")[:route_pattern]
    b = derive("https://ex.com/users/2")[:route_pattern]

    expect(a).to eq(b)
  end

  it "tolerates an unencoded space in the path by escaping it" do
    result = derive("http://ex.com/files/Copy of tempfile.php")

    expect(result[:canonical_url]).to eq("http://ex.com/files/Copy%20of%20tempfile.php")
    expect(result[:route_pattern]).to eq("ex.com/files/Copy%20of%20tempfile.php")
  end
end
