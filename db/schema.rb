# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_07_13_000003) do
  create_table "agent_runs", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "engagement_id", null: false
    t.datetime "finished_at"
    t.string "name", null: false
    t.integer "parent_id"
    t.text "prompt"
    t.text "reasoning"
    t.string "role", null: false
    t.datetime "started_at"
    t.string "status", default: "pending", null: false
    t.text "templated_output"
    t.datetime "updated_at", null: false
    t.index ["engagement_id"], name: "index_agent_runs_on_engagement_id"
    t.index ["parent_id"], name: "index_agent_runs_on_parent_id"
  end

  create_table "engagements", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "objective"
    t.text "report_html"
    t.string "report_pdf_path"
    t.string "scan_id", null: false
    t.string "status", default: "pending", null: false
    t.string "target", null: false
    t.datetime "updated_at", null: false
    t.index ["scan_id"], name: "index_engagements_on_scan_id"
  end

  create_table "events", force: :cascade do |t|
    t.integer "agent_run_id"
    t.datetime "created_at", null: false
    t.text "detail"
    t.integer "engagement_id", null: false
    t.string "kind", null: false
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id"], name: "index_events_on_agent_run_id"
    t.index ["engagement_id"], name: "index_events_on_engagement_id"
  end

  add_foreign_key "agent_runs", "agent_runs", column: "parent_id"
  add_foreign_key "agent_runs", "engagements"
  add_foreign_key "events", "agent_runs"
  add_foreign_key "events", "engagements"
end
