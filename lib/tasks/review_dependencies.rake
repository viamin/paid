# frozen_string_literal: true

namespace :review_dependencies do
  desc "Inspect prepared dependency build receipts (PROJECT_ID, USER_ID)"
  task list: :environment do
    user = TenantContext.with_system_access { User.find(ENV.fetch("USER_ID")) }
    puts JSON.pretty_generate(Tools::GetReviewDependencyImages.new(user: user, session: nil).call(project_id: Integer(ENV.fetch("PROJECT_ID"))))
  end

  desc "Prepare or register a review dependency image through the authorized tool (ACTION, PROJECT_ID, USER_ID, CONFIRMED=true)"
  task manage: :environment do
    user = TenantContext.with_system_access { User.find(ENV.fetch("USER_ID")) }
    result = Tools::ManageReviewDependencyImage.new(user: user, session: nil).call(
      project_id: Integer(ENV.fetch("PROJECT_ID")), action: ENV.fetch("ACTION"), confirmed: ENV["CONFIRMED"] == "true",
      source_revision: ENV["SOURCE_REVISION"], build_id: ENV["BUILD_ID"]&.to_i, published_reference: ENV["PUBLISHED_REFERENCE"]
    )
    puts JSON.pretty_generate(result)
  end
end
