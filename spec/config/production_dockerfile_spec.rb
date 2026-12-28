# frozen_string_literal: true

require "rails_helper"

class ProductionDockerfile < Pathname
end

# @spec PROD-CONFIG-007
RSpec.describe ProductionDockerfile, :no_db do
  subject(:dockerfile_source) { Rails.root.join("Dockerfile").read }

  it "copies the vendor tree before bundle install so the bundled path gem resolves" do
    expect(dockerfile_source).to include("COPY vendor/ ./vendor/")
    expect(dockerfile_source).not_to include("COPY vendor/* ./vendor/")
  end

  it "creates the runtime directories before compiling assets" do
    expect(dockerfile_source).to match(/mkdir -p log tmp\/pids tmp\/cache storage.*assets:precompile/m)
  end

  it "loads the Redis client in the final image without a running server" do
    expect(dockerfile_source).to include("bundle exec ruby -rredis -e 'Redis.new'")
  end
end
