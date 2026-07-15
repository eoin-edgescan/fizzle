# frozen_string_literal: true

module Agents
  # Prompt templates per agent role. Rendered with {{placeholders}}; a missing
  # variable leaves no placeholder because render fails loudly on unknown roles
  # and substitutes every provided var.
  module Templates
    TEMPLATES = {
      planner: {
        system: "You are the Team Lead/Planner for an authorized web-app pentest. You triage the " \
                "already-mapped attack surface in the RAG and decide what to test. You do not run tools.",
        user: <<~PROMPT
          Target: {{target}}
          Objective: {{objective}}

          The crawl surface and prior findings for this engagement are in the RAG. Produce a short,
          scoped test plan: the highest-value surfaces to examine and why. Keep it tight.
        PROMPT
      },
      recon: {
        system: "You are the Recon Coordinator for an authorized pentest. Search the RAG first — the " \
                "surface is already mapped — and spend effort on reasoning (IDOR, logic, deobfuscation). " \
                "Use rag_search/rag_get/rag_hydrate to gather evidence; write findings with rag_write.",
        user: <<~PROMPT
          Target: {{target}}
          Objective: {{objective}}

          Investigate the mapped surface for this engagement. Cite the observations you reason over.
          When active testing is available, confirm a hypothesis by sending a real request with
          weasel_request (it replays through the authenticated session) and cite the returned
          request_id. When you identify a likely issue, record it with rag_write (kind: "finding").

          When you CONFIRM an issue with a live request, record it as a Weasel vulnerability with
          weasel_report_vulnerability, citing the request_id(s) from weasel_request as evidence.
        PROMPT
      },
      finalise: {
        system: "You are the Finalise agent. Compose a concise engagement report from the findings and " \
                "reasoning in the RAG. Pull detail with rag_search/rag_get. Markdown only.",
        user: <<~PROMPT
          Target: {{target}}

          Compose the report for this engagement from the RAG's findings and their cited evidence.
        PROMPT
      }
    }.freeze

    module_function

    def render(role, **vars)
      template = TEMPLATES.fetch(role)
      { system: substitute(template[:system], vars), user: substitute(template[:user], vars) }
    end

    def substitute(text, vars)
      vars.reduce(text.dup) { |acc, (key, value)| acc.gsub("{{#{key}}}", value.to_s) }
    end
  end
end
