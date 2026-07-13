# frozen_string_literal: true

require "redcarpet"

module ReportsHelper
  MARKDOWN = Redcarpet::Markdown.new(
    Redcarpet::Render::HTML.new(escape_html: true),
    fenced_code_blocks: true, autolink: true, tables: true, no_intra_emphasis: true
  )

  def rendered_report(markdown)
    return "" if markdown.blank?

    MARKDOWN.render(markdown).html_safe
  end
end
