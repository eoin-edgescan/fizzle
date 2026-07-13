# frozen_string_literal: true

class Engagement < ApplicationRecord
  has_many :agent_runs, dependent: :destroy
  has_many :events, dependent: :destroy

  validates :scan_id, :target, presence: true

  enum :status, { pending: "pending", running: "running", completed: "completed", failed: "failed" },
       default: "pending"
end
