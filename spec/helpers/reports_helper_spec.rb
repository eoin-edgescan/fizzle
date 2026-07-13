# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReportsHelper, type: :helper do
  it "renders markdown headings and bold to html" do
    html = helper.rendered_report("# Title\n\nSome **bold** text.")

    expect(html).to include("<h1>Title</h1>")
    expect(html).to include("<strong>bold</strong>")
    expect(html).to be_html_safe
  end

  it "returns blank for nil" do
    expect(helper.rendered_report(nil)).to eq("")
  end
end
