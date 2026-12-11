# frozen_string_literal: true

# Run using bin/ci

CI.run do
  step "Setup", "bin/setup --skip-server"

  step "ApplicationJob queue inventory", "bin/rspec spec/config/application_job_queue_priority_spec.rb"

  step "Execution admission producer conformance", "bin/rails execution_admission:producer_conformance"

  step "Lint", "bin/lint"
  step "Security audit", "bin/audit"

  # Optional: set a green GitHub commit status to unblock PR merge.
  # Requires the `gh` CLI and `gh extension install basecamp/gh-signoff`.
  # if success?
  #   step "Signoff: All systems go. Ready for merge and deploy.", "gh signoff"
  # else
  #   failure "Signoff: CI failed. Do not merge or deploy.", "Fix the issues and try again."
  # end
end
