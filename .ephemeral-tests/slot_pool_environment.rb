# frozen_string_literal: true

require "json"
require "fileutils"

RSpec.configure do |config|
  config.before(:suite) do
    raise "Unexpected database framework" if defined?(ActiveRecord)
    raise "Wrong SDK" unless Temporalio::VERSION == "1.12.0"

    FileUtils.mkdir_p("tmp/test_prof")
    File.write("tmp/test_prof/slot-pool-5943-environment.json", JSON.generate(
      sdk: Temporalio::VERSION, database_framework_loaded: false,
      execution: "hosted isolated pure unit tests; no Rails, database or Temporal RPC"
    ))
  end
end
