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
      def fallback_reason(root:, revisions:, paths:)
        paths.select { |path| path.end_with?(".rb") }.each do |path|
          syntax = revisions.map { |sha| parse(bounded_source(root, sha, path)) }
          return "constant_defining_ruby_input" if syntax.compact.any? { |node| declares_constant?(node) }
          return "ruby_binding_changed" if syntax.map { |node| binding_signature(node) }.uniq.size > 1
        end
        nil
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

      def binding_signature(syntax)
        signature = []
        nodes = syntax ? [ [ syntax, [], false ] ] : []
        until nodes.empty?
          node, namespace, in_method = nodes.pop
          if %i[class_node module_node singleton_class_node].include?(node.type)
            name = node.type == :singleton_class_node ? node.expression.slice : node.constant_path.slice
            namespace += [ [ node.type, name ] ]
            signature << [ namespace, node.type == :class_node ? node.superclass&.slice : nil ]
          elsif node.type == :def_node
            signature << [ namespace, :method, node.name, node.receiver&.slice, node.parameters&.slice ]
            in_method = true
          elsif node.type == :call_node && namespace.any? && !in_method
            signature << [ namespace, :class_body_call, node.slice ]
          end
          node.compact_child_nodes.reverse_each { |child| nodes << [ child, namespace, in_method ] }
        end
        signature
      end

      def parse(source)
        return unless source

        require "prism"
        parsed = Prism.parse(source)
        RspecImpact.check(parsed.success?, "unparsed_ruby")
        parsed.value
      end

      def declares_constant?(syntax)
        nodes = [ syntax ]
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
