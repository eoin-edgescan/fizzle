# frozen_string_literal: true

class Event < ApplicationRecord
  belongs_to :engagement
  belongs_to :agent_run, optional: true

  validates :kind, :name, presence: true
end
