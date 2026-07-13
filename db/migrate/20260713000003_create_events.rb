# frozen_string_literal: true

class CreateEvents < ActiveRecord::Migration[8.0]
  def change
    create_table :events do |t|
      t.references :engagement, null: false, foreign_key: true
      t.references :agent_run, foreign_key: true
      t.string :kind, null: false
      t.string :name, null: false
      t.text :detail
      t.timestamps
    end
  end
end
