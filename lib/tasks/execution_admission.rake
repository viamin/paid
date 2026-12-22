# frozen_string_literal: true

require "json"

namespace :execution_admission do
  desc "Report RDR-084 producer conformance: source drift, unregistered container-creating " \
       "paths, and strict activation readiness. Read-only; it changes no flag, capacity, worker or reservation."
  # @spec EXECUTION-ADMISSION-010
  task producer_conformance: :environment do
    receipt = ExecutionAdmission::ProducerConformance.call
    puts JSON.pretty_generate(receipt)
    abort("execution admission producer conformance: #{receipt[:verdict]}") unless receipt[:verdict] == :conforming
  end
end
