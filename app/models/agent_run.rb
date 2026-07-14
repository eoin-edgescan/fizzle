# frozen_string_literal: true

class AgentRun < ApplicationRecord
  belongs_to :engagement
  belongs_to :parent, class_name: "AgentRun", optional: true
  has_many :children, class_name: "AgentRun", foreign_key: :parent_id, dependent: :destroy
  has_many :events, dependent: :nullify

  validates :role, :name, presence: true

  enum :status, { pending: "pending", running: "running", completed: "completed", failed: "failed",
                  cancelled: "cancelled" },
       default: "pending"

  after_create_commit lambda {
    broadcast_append_to engagement, target: "agent_runs",
                        partial: "agent_runs/agent_run", locals: { agent_run: self }
  }
  after_update_commit lambda {
    broadcast_replace_to engagement, target: ActionView::RecordIdentifier.dom_id(self),
                         partial: "agent_runs/agent_run", locals: { agent_run: self }
  }
end
