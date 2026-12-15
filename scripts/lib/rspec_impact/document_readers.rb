# frozen_string_literal: true

module Paid
  module RspecImpact
    # Keeps the documentation-Markdown source-input audit current: every reader
    # of Paid's own docs Markdown must be an always-run spec, and runtime code
    # must not read it at all.
    module DocumentReaders
      SCANNED_ROOTS = %w[app lib config spec].freeze
      RUNTIME_ROOTS = %w[app/ lib/ config/].freeze
      SCANNED_EXTENSIONS = "{rb,rake,erb}"
      STRING_LITERAL = /["']([^"'\n]*)["']/
      MAX_ARGUMENT_BYTES = 2_000
      # A literal that starts a repository-relative docs path.
      DOCS_LITERAL = %r{["'](?:\#\{Rails\.root\}/|\./|(?:\.\./)+)?docs[/"']}
      READ_CALL = %r{
        Rails\.root\.(?:join|glob)\(\s*#{DOCS_LITERAL}
        | Rails\.root\s*/\s*#{DOCS_LITERAL}
        | (?:File\.(?:read|readlines|foreach|open|binread)|IO\.(?:read|readlines)|Pathname(?:\.new)?
           |Dir\.(?:glob|children|each_child|entries)|Dir)\s*[(\[]\s*#{DOCS_LITERAL}
        | File\.(?:join|expand_path)\(\s*(?:(?:Rails\.root|__dir__)\s*,\s*)?(?:["']\.\.(?:/\.\.)*/?["']\s*,\s*)*#{DOCS_LITERAL}
      }x
      DATA_EXTENSION = /\.(?:ya?ml|json|jsonl|csv|txt|sql)\z/

      module_function

      # @spec TEST-SUITE-057
      def offenders(root:, policy:)
        files = SCANNED_ROOTS.flat_map { |directory| Dir.glob(File.join(root, directory, "**", "*.#{SCANNED_EXTENSIONS}")) }
        relative = files.map { |path| path.delete_prefix("#{root}/") }.sort
        readers = relative.select { |path| markdown_reader?(File.read(File.join(root, path))) }
        reviewed = policy.always_run(readers.select { |path| path.start_with?("spec/") })
        readers.select { |path| path.start_with?(*RUNTIME_ROOTS) || !reviewed.include?(path) }
      end

      # A docs read counts as a Markdown reader unless its arguments name only
      # data files; bare directories and wildcards may reach Markdown.
      def markdown_reader?(source)
        source.to_enum(:scan, READ_CALL).any? do
          call = Regexp.last_match
          bracket = call[0].index(/[(\[]/)
          text = bracket ? arguments(source, call.begin(0) + bracket) : source[call.begin(0)...(source.index("\n", call.begin(0)) || source.size)]
          literals = text.scan(STRING_LITERAL).flatten
          literals.any? { |literal| literal.end_with?(".md") || literal.include?("*") } ||
            literals.none? { |literal| literal.match?(DATA_EXTENSION) }
        end
      end

      def arguments(source, opening)
        depth = 0
        source[opening, MAX_ARGUMENT_BYTES].each_char.with_index do |character, index|
          depth += 1 if "([".include?(character)
          depth -= 1 if ")]".include?(character)
          return source[opening, index + 1] if depth.zero?
        end
        source[opening, MAX_ARGUMENT_BYTES]
      end
    end
  end
end
