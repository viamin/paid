# frozen_string_literal: true

# Pure coverage and collector-startup decisions. The spec helper performs I/O;
# policy cases can run without a subprocess each.
module SpecCoverageDecision
  module_function

  # Returns whether SimpleCov should start for this run.
  #
  # +env+ is the environment (the ENV object at runtime, or a Hash in tests).
  # +mutant_defined+ mirrors `defined?(::Mutant)` — Mutant loads spec_helper in
  # its main process and each forked worker inherits the state; whole-codebase
  # line coverage is near zero for a scoped mutation run and would trip the
  # minimum_coverage gate, so coverage is never started under Mutant.
  def call(env:, mutant_defined: false)
    return false if mutant_defined
    return env["COVERAGE"] != "false" if env.key?("COVERAGE")

    # DB-less verification runs intentionally execute a small subset of the
    # suite, so the global coverage floor creates false failures there.
    env["ALLOW_DBLESS_SPECS"] != "true"
  end

  # @spec TEST-SUITE-040
  def preload_frameworks?(env:, coverage_enabled:)
    coverage_enabled && env["RSPEC_IMPACT_COLLECT"] == "true" &&
      env["RSPEC_IMPACT_DISABLED"] != "1" && env["PAID_TIA_DISABLED"] != "true"
  end
end
