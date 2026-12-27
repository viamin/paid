# frozen_string_literal: true

require "rails_helper"

class RedisGemfile < Pathname
end

# @spec PROD-CONFIG-007
RSpec.describe RedisGemfile, :no_db do
  subject(:gemfile_source) { Rails.root.join("Gemfile").read }

  it "keeps redis available outside development and test groups for the readiness probe" do
    redis_line = gemfile_source.lines.find { |line| line.include?('gem "redis"') }

    expect(redis_line).to be_present
    expect(redis_line).not_to match(/^\s{2,}gem "redis"/)
  end
end
