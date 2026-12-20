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
      # Closed read-only method names: none can modify a receiver of any value
      # class a statically evaluable value can produce (Array, Hash, String,
      # Symbol, Regexp, Range, Numeric, Set, a Data or Struct class, or an
      # ActiveSupport duration). Unknown names stay mutations, as do every
      # indexed, attribute or compound write, so the closed set errs toward
      # full scope. Hash#merge is excluded because Set#merge mutates.
      # Comparisons and negation are pure on every value class, as are the
      # Kernel object queries.
      READ_METHODS = %i[
        == != < > <= >= <=> === !
        nil? is_a? kind_of? instance_of? respond_to?
        [] dig fetch include? exclude? member? key? has_key? has_value? value? index find_index rindex
        each each_key each_value each_pair each_with_index each_with_object each_slice each_cons each_line each_entry
        all? any? none? one? count size length bytesize empty? first last third fourth fifth second_to_last third_to_last
        tally present? blank? presence lazy
        map collect flat_map filter_map select filter find detect find_all reject sort sort_by
        min max min_by max_by minmax sum reduce inject group_by partition zip take take_while drop drop_while
        reverse rotate flatten compact uniq difference union intersection sample shuffle cover?
        keys values invert transform_values transform_keys deep_merge index_with
        chars lines bytes codepoints scrub tr tr_s sub gsub match match? scan start_with? end_with?
        hex oct ord chr encoding valid_encoding? ascii_only? center ljust rjust
        abs ceil floor round truncate finite? infinite? integer? zero? positive? negative? even? odd? bit_length digits
        fdiv modulo remainder ago from_now times in_seconds in_minutes in_hours in_days in_weeks
        source names options
        to_a to_h to_i to_f to_sym to_json to_proc to_set inspect deep_dup new members
      ].freeze
      CONDITIONAL_NODES = %i[if_node unless_node case_node when_node in_node while_node until_node for_node rescue_node].freeze
      # Calls that return a stored part of their receiver, so an assignment
      # through them aliases the constant the chain is rooted in; derived
      # values (`dup`, `merge`, `match`) do not.
      PART_READS = %i[[] dig fetch first last second third fourth fifth second_to_last third_to_last find detect itself freeze].freeze
      # Indexed, attribute and compound writes always mutate their receiver.
      MUTATING_WRITES = %i[call_operator_write_node call_or_write_node call_and_write_node
        index_operator_write_node index_or_write_node index_and_write_node
        index_target_node call_target_node].freeze
      # The compound forms of those writes. A plain assignment (`foo.bar = 1`)
      # is a call in the parsed tree, so the binding signature already records
      # it as a load-time statement.
      COMPOUND_WRITES = (MUTATING_WRITES - %i[index_target_node call_target_node]).freeze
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
        definitions = []
        load_time_calls = []
        mutations = []
        sources = []
        offsets = []
        nodes = [ [ result.value, [], false, false ] ]
        until nodes.empty?
          node, namespace, conditional, in_method = nodes.pop
          namespace = namespace + [ [ node.type, namespace_name(node) ] ] if namespace_node?(node)
          if ASSIGNMENTS.include?(node.type)
            assignment_nodes << [ node, namespace, conditional ]
            offsets << node.location.start_offset
          elsif mutating_call?(node)
            mutations << [ node, namespace ]
          end
          definitions << [ node, namespace ] if node.type == :def_node
          load_time_calls << [ node, namespace ] if node.type == :call_node && !in_method
          sources.concat(local_alias_sources(node, namespace))
          conditional ||= CONDITIONAL_NODES.include?(node.type)
          in_method ||= node.type == :def_node
          node.compact_child_nodes.reverse_each { |child| nodes << [ child, namespace, conditional, in_method ] }
        end
        sources.concat(load_time_argument_sources(definitions, load_time_calls))
        local_constants = assignment_nodes.filter_map { |node, namespace, _| assigned_constant(node, namespace) }.to_set
        aliases = local_aliases(sources, local_constants)
        mutated = mutations.flat_map do |node, namespace|
          references(node.receiver, namespace, local_constants, aliases, stored_parts_only: true)
        end.to_set
        assignments = assignment_nodes.map do |node, namespace, conditional|
          constant_assignment(node, namespace, conditional:, local_constants:, mutated:)
        end
        # A magic comment governs the constants after it, so its position among them is part of the inventory.
        magic = result.magic_comments.filter_map do |comment|
          key = comment.key.downcase.tr("-", "_")
          next unless CONSTANT_MAGIC_COMMENTS.include?(key)

          [ key, comment.value.downcase, offsets.count { |offset| offset < comment.key_loc.start_offset } ]
        end
        { assignments:, magic_comments: magic }
      end

      def constant_assignment(node, namespace, conditional:, local_constants:, mutated:)
        static = !conditional && !mutated.include?(assigned_constant(node, namespace))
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

        factory = factory_receiver(node.receiver)
        if node.block
          return BLOCK_FACTORIES.fetch(factory, []).include?(node.name) && definition_block?(node.block)
        end
        return true if FACTORIES.fetch(factory, []).include?(node.name)
        return false unless value_receiver?(node.receiver, local_constants, namespace)

        pure_method?(node.name, arguments.size)
      end

      def factory_receiver(node)
        return node.name if node.type == :constant_read_node
        return unless node.type == :constant_path_node && node.parent.nil? && node.slice.start_with?("::")

        node.name
      end

      # The closed pure-method forms: these method names with these arities do
      # not modify their receiver, so a call of one on a constant is a read.
      def pure_method?(name, argument_count)
        (UNARY_METHODS.include?(name) && argument_count.zero?) ||
          (ARGUMENT_METHODS.include?(name) && argument_count <= 1) ||
          (NUMERIC_OPERATORS.include?(name) && argument_count == 1)
      end

      def mutating_call?(node)
        MUTATING_WRITES.include?(node.type) ||
          (node.type == :call_node && node.receiver && (!read_only_call?(node) || mutating_block_argument?(node)))
      end

      # A symbol-to-proc argument names the method run on every element the
      # receiver yields, so a non-read-only name may mutate the receiver's
      # constant through them.
      def mutating_block_argument?(node)
        block = node.block
        return false unless block&.type == :block_argument_node && block.expression.is_a?(Prism::SymbolNode)

        name = block.expression.value.to_sym
        !(READ_METHODS.include?(name) || pure_method?(name, 0))
      end

      # A call that cannot modify its receiver: a closed read-only name, or a
      # closed pure method form with matching arity.
      def read_only_call?(node)
        READ_METHODS.include?(node.name) ||
          pure_method?(node.name, node.arguments&.arguments&.size || 0)
      end

      # Local names that may hold or yield a constant's value: assigned locals,
      # multi-assignment targets, iteration parameters, for indexes and
      # defaulted method parameters. Assignments alias only stored parts;
      # parameters receive whatever the receiver yields.
      def local_alias_sources(node, namespace)
        case node.type
        when :local_variable_write_node
          [ [ [ node.name ], namespace, node.value, true ] ]
        when :multi_write_node
          targets = (node.lefts + node.rights + [ node.rest ]).compact
          names = targets.flat_map { |target| target_names(target) }
          names.empty? ? [] : [ [ names, namespace, node.value, true ] ]
        when :for_node
          names = target_names(node.index)
          names.empty? ? [] : [ [ names, namespace, node.collection, false ] ]
        when :call_node
          block_alias_sources(node, namespace)
        when :def_node
          parameters = node.parameters
          return [] unless parameters

          (parameters.optionals + parameters.keywords).filter_map do |parameter|
            [ [ parameter.name ], namespace, parameter.value, true ] if parameter.respond_to?(:value) && parameter.value
          end
        else
          []
        end
      end

      # Call arguments can replace defaults or supply parameters with no default.
      # Runtime calls trace the defining method, while load-time calls do not.
      def load_time_argument_sources(definitions, calls)
        definitions.flat_map do |definition, namespace|
          next [] unless definition.parameters

          calls.flat_map do |call, call_namespace|
            next [] unless callable_scope(namespace, definition.receiver) == callable_scope(call_namespace, call.receiver)
            next [] unless call.name == definition.name

            parameter_argument_sources(definition.parameters, call.arguments&.arguments || [], namespace)
          end
        end
      end

      def callable_scope(namespace, receiver)
        scope = namespace.dup
        singleton = scope.pop.last if scope.last&.first == :singleton_class_node
        receiver_name = receiver&.slice || singleton
        receiver_name = nil if receiver_name == "self"
        lexical_scope = namespace_segments(scope)
        return lexical_scope unless receiver_name
        return [ lexical_scope, receiver_name ] unless constant_callable_receiver?(receiver, receiver_name)

        receiver_scope(receiver_name, lexical_scope)
      end

      def constant_callable_receiver?(receiver, receiver_name)
        expression = receiver || parse(receiver_name).value.statements.body.first
        constant_path?(expression)
      end

      def receiver_scope(receiver_name, lexical_scope)
        explicit_scope = receiver_name.delete_prefix("::").split("::")
        return explicit_scope if receiver_name.start_with?("::") || lexical_scope.empty?
        return explicit_scope if lexical_scope.first == explicit_scope.first
        return lexical_scope + explicit_scope.drop(1) if lexical_scope.last == explicit_scope.first

        lexical_scope + explicit_scope
      end

      def parameter_argument_sources(parameters, arguments, namespace)
        keyword_hash = arguments.last if arguments.last&.type == :keyword_hash_node
        positional = parameters.requireds + parameters.optionals
        sources = positional.zip(arguments.reject { |argument| argument.equal?(keyword_hash) }).filter_map do |parameter, argument|
          [ [ parameter.name ], namespace, argument, true ] if argument && parameter.respond_to?(:name)
        end
        return sources unless keyword_hash

        keywords = keyword_hash.elements.filter_map do |element|
          next unless element.type == :assoc_node

          key = element.key
          [ key.value.to_sym, element.value ] if key.type == :symbol_node
        end.to_h
        sources + parameters.keywords.filter_map do |parameter|
          argument = keywords[parameter.name]
          [ [ parameter.name ], namespace, argument, true ] if argument
        end
      end

      # Block parameters receive the receiver's elements, so they may carry a
      # constant's value when the call's receiver reaches one.
      def block_alias_sources(node, namespace)
        return [] unless node.receiver && node.block&.type == :block_node

        parameters = node.block.parameters
        names = case parameters&.type
        when :block_parameters_node
          inner = parameters.parameters
          params = inner.requireds + inner.optionals + inner.posts + [ inner.rest, inner.keyword_rest, inner.block ]
          params.compact.flat_map { |param| target_names(param) }
        when :numbered_parameters_node
          (1..parameters.maximum).map { |index| :"_#{index}" }
        when :it_parameters_node
          [ :it ]
        else []
        end
        names.empty? ? [] : [ [ names, namespace, node.receiver, false ] ]
      end

      def target_names(node)
        return (node.lefts + node.rights + [ node.rest ]).compact.flat_map { |target| target_names(target) } if node.type == :multi_target_node
        return target_names(node.expression) if node.type == :splat_node && node.expression

        node.respond_to?(:name) && node.name ? [ node.name ] : []
      end

      # Local names bound to the constants they can reach, iterated until the
      # bindings settle, so an alias of an alias resolves too.
      def local_aliases(sources, local_constants)
        aliases = {}
        loop do
          changed = false
          sources.each do |names, namespace, value, stored_parts_only|
            reachable = references(value, namespace, local_constants, aliases, stored_parts_only:)
            next if reachable.empty?

            names.each do |name|
              bound = aliases.fetch(name, []) | reachable
              changed ||= bound != aliases[name]
              aliases[name] = bound
            end
          end
          break unless changed
        end
        aliases
      end

      # Constants an expression reaches: the receiver spine it evaluates
      # through — a direct constant reference, a local read, a call chain
      # rooted in either, or an array or hash literal holding one. Call
      # arguments do not reach the constant. An implicit-self call counts as a
      # local read. Assignments alias only stored parts, so with
      # `stored_parts_only` the chain continues through part reads alone.
      def references(node, namespace, local_constants, aliases, stored_parts_only: false)
        constants = []
        locals = []
        nodes = node ? [ node ] : []
        until nodes.empty?
          current = nodes.pop
          case current.type
          when :constant_read_node, :constant_path_node
            target = current.type == :constant_read_node ? current.name.to_s : current.slice
            constants << resolved_local_constant(target, namespace, local_constants)
          when :local_variable_read_node, :it_local_variable_read_node
            locals << (current.type == :it_local_variable_read_node ? :it : current.name)
          when :call_node
            locals << current.name if current.receiver.nil?
            nodes << current.receiver if current.receiver && (!stored_parts_only || PART_READS.include?(current.name))
          when :array_node, :hash_node, :keyword_hash_node
            nodes.concat(current.elements)
          when :assoc_node
            nodes.concat([ current.key, current.value ].compact)
          when :parentheses_node, :statements_node
            nodes.concat(Array(current.body))
          when :begin_node
            nodes.concat([ current.statements, current.rescue_clause, current.else_clause ].compact)
          when :if_node
            nodes.concat([ current.statements, current.subsequent ].compact)
          else
            nodes.concat(current.compact_child_nodes)
          end
        end
        (constants.compact + locals.flat_map { |name| aliases[name] || [] }).uniq
      end

      def resolved_local_constant(target, namespace, local_constants)
        qualified = target.delete_prefix("::")
        return local_constants.include?(qualified) ? qualified : nil if target.start_with?("::")

        segments = namespace_segments(namespace)
        segments.size.downto(0).each do |length|
          candidate = [ *segments.first(length), qualified ].join("::")
          return candidate if local_constants.include?(candidate)
        end
        nil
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
          elsif COMPOUND_WRITES.include?(node.type) && (namespace.any? || top_level_calls) && !in_method
            signature << [ namespace, :class_body_write, node.slice ]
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
