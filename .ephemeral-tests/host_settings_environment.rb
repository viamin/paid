# frozen_string_literal: true

require "json"
require "fileutils"
require "temporalio/client"
RSpec.configure do |config|
  config.before(:suite) do
    role = ActiveRecord::Base.connection.select_one("SELECT current_user AS name, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user")
    raise "Expected observed nonprivileged CI role" unless role && role["rolsuper"] == false && role["rolbypassrls"] == false
    sdk = Gem.loaded_specs.fetch("temporalio").version.to_s
    raise "Unexpected Temporal SDK" unless sdk == "1.12.0"
    FileUtils.mkdir_p("tmp/test_prof")
    File.write("tmp/test_prof/host-settings-5916-environment.json", JSON.generate(role: role, sdk: sdk, client_loaded: defined?(Temporalio::Client), execution: "hosted isolated CI; no live Temporal RPC or worker adoption"))
  end
end
