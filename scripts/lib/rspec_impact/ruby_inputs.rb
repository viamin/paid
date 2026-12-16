# frozen_string_literal: true

require "set"
require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module RubyInputs
      ASSIGNMENTS = %i[constant_write_node constant_path_write_node constant_target_node constant_path_target_node
        constant_and_write_node constant_or_write_node constant_operator_write_node
        constant_path_and_write_node constant_path_or_write_node constant_path_operator_write_node].freeze
      MAX_BYTES = 1024 * 1024
      CONSTANT_MAGIC_COMMENTS = %w[frozen_string_literal shareable_constant_value].freeze
      LITERALS = %i[string_node symbol_node integer_node float_node rational_node imaginary_node true_node false_node
        nil_node regular_expression_node].freeze
      INTERPOLATIONS = %i[interpolated_string_node interpolated_symbol_node interpolated_regular_expression_node].freeze
      FACTORIES = { Data: %i[define], Struct: %i[new], Set: %i[new], Regexp: %i[new union escape], Arel: %i[sql] }.freeze
      BLOCK_FACTORIES = { Data: %i[define], Struct: %i[new] }.freeze
      UNARY_METHODS = %i[freeze dup strip squish chomp downcase upcase to_s to_sym
        second seconds minute minutes hour hours day days week weeks month months year years
        byte bytes kilobyte kilobytes megabyte megabytes gigabyte gigabytes].freeze
      ARGUMENT_METHODS = %i[split join].freeze
      NUMERIC_OPERATORS = %i[+ - * / % **].freeze
      CONDITIONAL_NODES = %i[if_node unless_node case_node when_node in_node while_node until_node for_node rescue_node].freeze
      IGNORED_FIELDS = %i[node_id location].freeze
      VALUE_CONSTANT = /\A[A-Z][A-Z0-9_]*\z/

      module_function

      # @spec TEST-SUITE-035
      def fallback_reason(root:, revisions:, paths:)
        paths.select { |path| path.end_with?(".rb") }.each do |path|
          parsed = revisions.map { |sha| parse(bounded_source(root, sha, path)) }
          return "constant_defining_ruby_input" if constant_fallback?(parsed)
          top_level = !path.end_with?("_spec.rb")
          return "ruby_binding_changed" if parsed.map { |result| binding_signature(result&.value, top_level_calls: top_level) }.uniq.size > 1
        end
        nil
      end

      def constant_fallback?(parsed)
        inventories = parsed.map { |result| result && constant_inventory(result) }
        return false if inventories.compact.all? { |inventory| inventory.fetch(:assignments).empty? }
        return true if inventories.include?(nil) || inventories.uniq.size > 1

        !inventories.first.fetch(:assignments).all? { |assignment| assignment.fetch(:static) }
      end

      def constant_inventory(result)
        assignment_nodes = []
        offsets = []
        nodes = [ [ result.value, [], false ] ]
        until nodes.empty?
          node, namespace, conditional = nodes.pop
          namespace = namespace + [ [ node.type, namespace_name(node) ] ] if namespace_node?(node)
          if ASSIGNMENTS.include?(node.type)
            assignment_nodes << [ node, namespace, conditional ]
            offsets << node.location.start_offset
          end
          conditional ||= CONDITIONAL_NODES.include?(node.type)
          node.compact_child_nodes.reverse_each { |child| nodes << [ child, namespace, conditional ] }
        end
        local_constants = assignment_nodes.filter_map { |node, namespace, _| assigned_constant(node, namespace) }.to_set
        assignments = assignment_nodes.map do |node, namespace, conditional|
          constant_assignment(node, namespace, conditional:, local_constants:)
        end
        # A magic comment governs the constants after it, so its position among them is part of the inventory.
        magic = result.magic_comments.filter_map do |comment|
          key = comment.key.downcase.tr("-", "_")
          next unless CONSTANT_MAGIC_COMMENTS.include?(key)

          [ key, comment.value.downcase, offsets.count { |offset| offset < comment.key_loc.start_offset } ]
        end
        { assignments:, magic_comments: magic }
      end

      def constant_assignment(node, namespace, conditional:, local_constants:)
        static = !conditional
        case node.type
        when :constant_write_node
          { namespace: namespace, target: node.name.to_s, value: fingerprint(node.value),
            static: static && static?(node.value, local_constants, namespace) }
        when :constant_path_write_node
          { namespace: namespace, target: node.target.slice, value: fingerprint(node.value),
            static: static && constant_path?(node.target) && static?(node.value, local_constants, namespace) }
        else
          { namespace: namespace, target: node.slice, value: fingerprint(node), static: false }
        end
      end

      # Parsed content, including heredoc bodies that lie outside a node's source span.
      def fingerprint(node)
        fields = node.deconstruct_keys(nil).reject do |key, value|
          IGNORED_FIELDS.include?(key) || key.end_with?("_loc") || value.is_a?(Prism::Location)
        end
        [ node.type, fields.transform_values { |value| fingerprint_value(value) }.sort_by { |key, _| key } ]
      end

      def fingerprint_value(value)
        case value
        when Prism::Node then fingerprint(value)
        when Array then value.map { |item| fingerprint_value(item) }
        else value
        end
      end

      def static?(node, local_constants = [], namespace = [])
        return true if node.nil?

        case node.type
        when *LITERALS then true
        when *INTERPOLATIONS then node.parts.all? { |part| static_part?(part, local_constants, namespace) }
        when :array_node then node.elements.all? { |element| static?(element, local_constants, namespace) }
        when :hash_node, :keyword_hash_node
          node.elements.all? do |element|
            element.type == :assoc_node && static?(element.key, local_constants, namespace) &&
              static?(element.value, local_constants, namespace)
          end
        when :range_node
          static?(node.left, local_constants, namespace) && static?(node.right, local_constants, namespace)
        when :constant_read_node, :constant_path_node then local_constant?(node, local_constants, namespace)
        when :parentheses_node then static?(node.body, local_constants, namespace)
        when :statements_node then node.body.all? { |statement| static?(statement, local_constants, namespace) }
        when :call_node then static_call?(node, local_constants, namespace)
        else false
        end
      end

      def static_part?(part, local_constants, namespace)
        part.type == :string_node ||
          (part.type == :embedded_statements_node && static?(part.statements, local_constants, namespace))
      end

      def static_call?(node, local_constants, namespace)
        arguments = node.arguments&.arguments || []
        return false unless node.receiver && arguments.all? { |argument| static?(argument, local_constants, namespace) }

        factory = node.receiver.type == :constant_read_node ? node.receiver.name : nil
        if node.block
          return BLOCK_FACTORIES.fetch(factory, []).include?(node.name) && definition_block?(node.block)
        end
        return true if FACTORIES.fetch(factory, []).include?(node.name)
        return false unless value_receiver?(node.receiver, local_constants, namespace)

        (UNARY_METHODS.include?(node.name) && arguments.empty?) ||
          (ARGUMENT_METHODS.include?(node.name) && arguments.size <= 1) ||
          (NUMERIC_OPERATORS.include?(node.name) && arguments.size == 1)
      end

      # Value methods may run on literals and value constants, never on classes or
      # modules, whose same-named singleton methods may be project code.
      def value_receiver?(node, local_constants, namespace)
        case node.type
        when :constant_read_node, :constant_path_node
          node.name.to_s.match?(VALUE_CONSTANT) && local_constant?(node, local_constants, namespace)
        else static?(node, local_constants, namespace)
        end
      end

      def assigned_constant(node, namespace)
        target = case node.type
        when :constant_write_node then node.name.to_s
        when :constant_path_write_node then node.target.slice
        end
        qualify_constant(target, namespace) if target
      end

      def local_constant?(node, local_constants, namespace)
        target = node.type == :constant_read_node ? node.name.to_s : node.slice
        local_constants.include?(qualify_constant(target, namespace))
      end

      def qualify_constant(target, namespace)
        return target.delete_prefix("::") if target.start_with?("::")

        [ *namespace_segments(namespace), target ].join("::")
      end

      def namespace_segments(namespace)
        namespace.flat_map { |_type, name| name.delete_prefix("::").split("::") }
      end

      def definition_block?(block)
        block.type == :block_node && block.parameters.nil? &&
          (block.body.nil? || (block.body.type == :statements_node && block.body.body.all? { |statement| statement.type == :def_node }))
      end

      def constant_path?(node)
        case node.type
        when :constant_read_node then true
        when :constant_path_node, :constant_path_target_node then node.parent.nil? || constant_path?(node.parent)
        else false
        end
      end

      def namespace_node?(node) = %i[class_node module_node singleton_class_node].include?(node.type)

      def namespace_name(node) = node.type == :singleton_class_node ? node.expression.slice : node.constant_path.slice

      def bounded_source(root, sha, path)
        entries = RspecImpact.git(root, "ls-tree", "-l", "-z", sha, "--", path).split("\0")
        entry = entries.find { |row| row.split("\t", 2).last == path }
        return unless entry

        mode, type, _object, size = entry.split("\t", 2).first.split
        RspecImpact.check(type == "blob" && %w[100644 100755].include?(mode), "ruby_source_unavailable")
        RspecImpact.check(Integer(size) <= MAX_BYTES, "ruby_source_too_large")
        RspecImpact.git(root, "show", "#{sha}:#{path}")
      end

      # Changed spec files run themselves, so only other inputs record top-level load-time calls.
      def binding_signature(syntax, top_level_calls: false)
        signature = []
        nodes = syntax ? [ [ syntax, [], false ] ] : []
        until nodes.empty?
          node, namespace, in_method = nodes.pop
          if namespace_node?(node)
            namespace += [ [ node.type, namespace_name(node) ] ]
            signature << [ namespace, node.type == :class_node ? node.superclass&.slice : nil ]
          elsif node.type == :def_node
            signature << [ namespace, :method, node.name, node.receiver&.slice, node.parameters&.slice ]
            in_method = true
          elsif node.type == :call_node && (namespace.any? || top_level_calls) && !in_method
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
        parsed
      end
    end
  end
end
