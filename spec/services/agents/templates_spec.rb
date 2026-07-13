# frozen_string_literal: true

require "rails_helper"

RSpec.describe Agents::Templates do
  it "renders a role's system and user prompts with substitutions" do
    rendered = described_class.render(:recon, target: "https://t/", objective: "find IDOR")

    expect(rendered[:system]).to be_present
    expect(rendered[:user]).to include("https://t/").and include("find IDOR")
    expect(rendered[:user]).not_to include("{{")
  end

  it "raises for an unknown role" do
    expect { described_class.render(:nope) }.to raise_error(KeyError)
  end
end
