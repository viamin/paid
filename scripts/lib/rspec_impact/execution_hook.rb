# frozen_string_literal: true

require_relative "../rspec_impact"
require "rspec/core/formatters/json_formatter"

# @spec TEST-SUITE-047 TEST-SUITE-048
receipt_path = ENV.fetch("RSPEC_IMPACT_EXECUTION_RECEIPT")
execution_root = File.expand_path(ENV.fetch("RSPEC_IMPACT_EXECUTION_ROOT"))
RSpec.configure do |config|
  config.after(:suite) do
    path = receipt_path
    root = execution_root
    receipt = Paid::RspecImpact.read_json(path)
    files = RSpec.configuration.files_to_run.map do |file|
      absolute = File.expand_path(file, root)
      Paid::RspecImpact.check(absolute.start_with?(root + "/"), "execution_scope_mismatch")
      absolute.delete_prefix(root + "/")
    end.sort
    valid = receipt["pid"] == Process.pid && receipt["status"] == "started" && files == receipt.fetch("spec_files").sort
    Paid::RspecImpact.write_json(path, receipt.merge("status" => valid ? "reported" : "invalid", "executed_spec_files" => files))
    Paid::RspecImpact.check(valid, "execution_scope_mismatch")
    formatters = RSpec.configuration.formatters.grep(RSpec::Core::Formatters::JsonFormatter)
    next unless formatters.one? && formatters.first.output.respond_to?(:path)

    formatter = formatters.first
    report_path = File.expand_path(formatter.output.path, root)
    next unless report_path.start_with?(root + "/")

    finalizer = Object.new
    finalizer.define_singleton_method(:close) do |_notification|
      formatter.output.flush
      bytes = Paid::RspecImpact.read_bytes(report_path)
      current = Paid::RspecImpact.read_json(path)
      Paid::RspecImpact.check(current["pid"] == Process.pid && current["status"] == "reported", "execution_scope_mismatch")
      Paid::RspecImpact.write_json(path, current.merge("report_path" => report_path.delete_prefix(root + "/"),
        "report_sha256" => Digest::SHA256.hexdigest(bytes)))
    end
    RSpec.configuration.reporter.register_listener(finalizer, :close)
  end
end
