# frozen_string_literal: true

require "json"
require "open3"
require "set"

module Paid
  module RspecImpact
    # Routes are drawn while the application boots, so no example records them;
    # a routing change selects the specs that exercise routing instead.
    module RoutingInputs
      ROUTING = %r{\Aconfig/routes(?:\.rb|/.+\.rb)\z}
      WEB_SPECS = %w[spec/requests/ spec/routing/ spec/controllers/ spec/mailers/ spec/views/ spec/helpers/].freeze
      URL_HELPER_REFERENCE = 'url_helpers|Rails\.application\.routes'

      module_function

      def paths(changed) = changed.select { |path| path.match?(ROUTING) }

      # @spec TEST-SUITE-061
      def consumers(root:, candidate:, map_paths:, scope:)
        helpers = url_helper_files(root, candidate)
        dependent = map_paths.flat_map do |path|
          JSON.parse(File.read(path)).fetch("spec_dependencies").filter_map do |spec, inputs|
            spec if inputs.any? { |input| helpers.include?(input) }
          end
        end
        (scope.select { |spec| spec.start_with?(*WEB_SPECS) } + (dependent & scope)).uniq.sort
      end

      def url_helper_files(root, candidate)
        output, _error, status = Open3.capture3("git", "-C", root, "grep", "-l", "-z", "-E", URL_HELPER_REFERENCE,
          RspecImpact.revision(candidate), "--", "app", "lib", "config")
        RspecImpact.check(status.success? || status.exitstatus == 1, "history_unavailable")
        output.split("\0").map { |entry| entry.split(":", 2).last }
          .select { |path| path.end_with?(".rb") && !path.match?(ROUTING) }.to_set
      end
    end
  end
end
