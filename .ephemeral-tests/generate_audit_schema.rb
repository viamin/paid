# frozen_string_literal: true

require "rails_helper"

RSpec.configure do |config|
  config.before(:suite) do
    raise "Isolated CI test database required" unless ENV["CI"] == "true" && Rails.env.test?

    migrations = ActiveRecord::Base.connection_pool.migration_context.migrations
    names = %w[ExcludeProjectAuditTimestampChanges OptimizeLogidzeBusinessRowConversions ExcludeUserSettingsOperationalAuditChanges]
    names.each do |name|
      migration = migrations.find { |candidate| candidate.name == name }
      raise "Missing migration #{name}" unless migration

      migration.migrate(:up)
    end
    FileUtils.mkdir_p(Rails.root.join("tmp/test_prof"))
    File.open(Rails.root.join("tmp/test_prof/generated-audit-schema.rb"), "w") do |stream|
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, stream)
    end
  end
end
