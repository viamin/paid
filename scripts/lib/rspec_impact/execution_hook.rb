# frozen_string_literal: true

require_relative "../rspec_impact"

# @spec TEST-SUITE-047 TEST-SUITE-048
RSpec.configure do |config|
  config.after(:suite) do
    path = ENV.fetch("RSPEC_IMPACT_EXECUTION_RECEIPT")
    root = File.expand_path(ENV.fetch("RSPEC_IMPACT_EXECUTION_ROOT"))
    receipt = Paid::RspecImpact.read_json(path)
    files = RSpec.configuration.files_to_run.map do |file|
      absolute = File.expand_path(file, root)
      Paid::RspecImpact.check(absolute.start_with?(root + "/"), "execution_scope_mismatch")
      absolute.delete_prefix(root + "/")
    end.sort
    valid = receipt["pid"] == Process.pid && receipt["status"] == "started" && files == receipt.fetch("spec_files").sort
    Paid::RspecImpact.write_json(path, receipt.merge("status" => valid ? "reported" : "invalid", "executed_spec_files" => files))
    Paid::RspecImpact.check(valid, "execution_scope_mismatch")
  end
end
