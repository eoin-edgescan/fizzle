# frozen_string_literal: true

class CreateAgentRuns < ActiveRecord::Migration[8.0]
  def change
    create_table :agent_runs do |t|
      t.references :engagement, null: false, foreign_key: true
      t.references :parent, foreign_key: { to_table: :agent_runs }
      t.string :role, null: false
      t.string :name, null: false
      t.string :status, null: false, default: "pending"
      t.text :prompt
      t.text :reasoning
      t.text :templated_output
      t.datetime :started_at
      t.datetime :finished_at
      t.timestamps
    end
  end
end
