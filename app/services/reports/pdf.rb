# frozen_string_literal: true

require "prawn"
require "fileutils"

module Reports
  # Renders the finalise agent's Markdown report to a PDF with built-in Prawn
  # fonts (no external binary). Parses the subset of Markdown a report uses:
  # headings, bold, inline code, and bullet lists.
  module Pdf
    ACCENT = "1F6FEB"
    INK = "24292F"
    MUTED = "6A737D"

    def self.generate(engagement:, markdown:, dir: Rails.root.join("tmp", "reports"))
      FileUtils.mkdir_p(dir.to_s)
      path = File.join(dir.to_s, "engagement_#{engagement.id}.pdf")

      Prawn::Document.generate(path, margin: [54, 54, 60, 54]) do |pdf|
        pdf.fill_color INK
        title_block(pdf, engagement)
        render_body(pdf, markdown)
      end
      path
    end

    def self.title_block(pdf, engagement)
      pdf.fill_color ACCENT
      pdf.text "FIZZLE", size: 9, style: :bold, character_spacing: 3
      pdf.fill_color INK
      pdf.text "Engagement Report", size: 22, style: :bold
      pdf.fill_color MUTED
      pdf.text "Target: #{engagement.target}  -  scan #{engagement.scan_id}  -  ##{engagement.id}", size: 9
      pdf.fill_color INK
      pdf.move_down 6
      pdf.stroke_horizontal_rule
      pdf.move_down 14
    end

    def self.render_body(pdf, markdown)
      markdown.to_s.each_line do |raw|
        line = raw.chomp
        if (m = line.match(/\A(\#{1,3})\s+(.*)/))
          pdf.move_down 8
          pdf.text escape(m[2]), size: { 1 => 15, 2 => 13, 3 => 11 }.fetch(m[1].length, 11),
                                 style: :bold, inline_format: true
        elsif line.strip.start_with?("- ", "* ")
          pdf.indent(12) { pdf.text "• #{escape(line.strip[2..])}", inline_format: true }
        elsif line.strip.empty?
          pdf.move_down 6
        else
          pdf.text escape(line), inline_format: true
        end
      end
    end

    # Convert **bold** and `code` to Prawn inline markup; escape stray tag chars.
    # Scrub to ASCII first: Prawn's built-in AFM fonts raise on characters outside
    # Windows-1252, so exotic report content (smart quotes, emoji) would otherwise
    # blow up PDF generation.
    def self.escape(text)
      ascii = text.to_s.encode("US-ASCII", invalid: :replace, undef: :replace, replace: "")
      out = ascii.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
      out.gsub(/\*\*(.+?)\*\*/, '<b>\1</b>').gsub(/`(.+?)`/, '<font name="Courier">\1</font>')
    end
  end
end
