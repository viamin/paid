# frozen_string_literal: true

paths = %w[
  spec/jobs/process_run_queue_job_coalescing_spec.rb
  spec/services/chat_sessions/reopen_spec.rb
  spec/jobs/technical_prerequisite_validation_job_spec.rb
  spec/jobs/technical_prerequisite_validation_sweep_job_spec.rb
  spec/jobs/retry_failed_auto_pick_create_pr_job_spec.rb
  spec/temporal/activities/complete_review_goal_activity_spec.rb
  spec/temporal/activities/run_agent_activity_spec.rb
]
ranks = paths.each_with_index.to_h
RSpec.configure do |config|
  config.register_ordering(:queue_fixture) do |items|
    items.sort_by do |item|
      [ ranks.fetch(item.metadata[:file_path].to_s.delete_prefix("./"), paths.length), item.metadata[:line_number] || 0 ]
    end
  end
end
