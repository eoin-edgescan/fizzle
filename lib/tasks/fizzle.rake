# frozen_string_literal: true

namespace :fizzle do
  desc "Run an engagement: rake 'fizzle:run[scan_id,target,objective]'"
  task :run, %i[scan_id target objective] => :environment do |_t, args|
    engagement = Engagement.create!(scan_id: args[:scan_id], target: args[:target], objective: args[:objective])
    Engagements::Launcher.call(engagement, async: false)
    puts "Engagement #{engagement.id}: #{engagement.reload.status}"
    puts engagement.report_html
  end
end
