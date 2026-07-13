# frozen_string_literal: true

class Engagement < ApplicationRecord
  has_many :agent_runs, dependent: :destroy
  has_many :events, dependent: :destroy

  validates :scan_id, :target, presence: true

  enum :status, { pending: "pending", running: "running", completed: "completed", failed: "failed" },
       default: "pending"

  after_update_commit lambda {
    broadcast_replace_to self, target: "engagement_status",
                         html: %(<span id="engagement_status" class="badge #{status}">#{status}</span>)
    broadcast_replace_to self, target: "report",
                         partial: "engagements/report", locals: { engagement: self }
  }
end
