# frozen_string_literal: true

class Event < ApplicationRecord
  belongs_to :engagement
  belongs_to :agent_run, optional: true

  validates :kind, :name, presence: true

  after_create_commit lambda {
    next unless agent_run

    broadcast_append_to engagement,
                        target: "events_#{ActionView::RecordIdentifier.dom_id(agent_run)}",
                        partial: "events/event", locals: { event: self }
  }
end
