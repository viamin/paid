# frozen_string_literal: true

# Diagnostic-only fixture collision. Never merge into the application branch.
RSpec.configure do |config|
  config.before do |example|
    if example.full_description == "PartialCloseouts::Reconcile records the created number before the local upsert so a crash mid-reconcile does not duplicate the issue"
      parent.update!(github_number: 448)
    end
  end
end
