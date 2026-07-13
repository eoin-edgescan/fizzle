# frozen_string_literal: true

class CreateEngagements < ActiveRecord::Migration[8.0]
  def change
    create_table :engagements do |t|
      t.string :scan_id, null: false
      t.string :target, null: false
      t.text :objective
      t.string :status, null: false, default: "pending"
      t.text :report_html
      t.string :report_pdf_path
      t.timestamps
    end
    add_index :engagements, :scan_id
  end
end
