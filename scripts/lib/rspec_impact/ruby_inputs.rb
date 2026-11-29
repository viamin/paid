# frozen_string_literal: true

require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module RubyInputs
      ASSIGNMENTS = %i[constant_write_node constant_path_write_node constant_target_node constant_path_target_node
        constant_and_write_node constant_or_write_node constant_operator_write_node
        constant_path_and_write_node constant_path_or_write_node constant_path_operator_write_node].freeze
      MAX_BYTES = 1024 * 1024

      module_function

      # @spec TEST-SUITE-035
      def constant_defining?(root:, revisions:, paths:)
        paths.select { |path| path.end_with?(".rb") }.any? do |path|
          revisions.any? do |sha|
            source = bounded_source(root, sha, path)
            source && declares_constant?(source)
          end
        end
      end

      def bounded_source(root, sha, path)
        entries = RspecImpact.git(root, "ls-tree", "-l", "-z", sha, "--", path).split("\0")
        entry = entries.find { |row| row.split("\t", 2).last == path }
        return unless entry

        mode, type, _object, size = entry.split("\t", 2).first.split
        RspecImpact.check(type == "blob" && %w[100644 100755].include?(mode), "ruby_source_unavailable")
        RspecImpact.check(Integer(size) <= MAX_BYTES, "ruby_source_too_large")
        RspecImpact.git(root, "show", "#{sha}:#{path}")
      end

      def declares_constant?(source)
        require "prism"
        parsed = Prism.parse(source)
        RspecImpact.check(parsed.success?, "unparsed_ruby")
        nodes = [ parsed.value ]
        until nodes.empty?
          node = nodes.pop
          return true if ASSIGNMENTS.include?(node.type)

          nodes.concat(node.compact_child_nodes)
        end
        false
      end
    end
  end
end
