# frozen_string_literal: true

module Paid
  module RspecImpact
    # Keeps the audited-input source audit current: every reader of Paid's own
    # documentation Markdown, development container, workflows, JavaScript
    # manifests or template source must be an always-run spec, and runtime code
    # must not read them at all.
    module AuditedInputReaders
      SCANNED_ROOTS = %w[app lib config spec].freeze
      RUNTIME_ROOTS = %w[app/ lib/ config/].freeze
      SCANNED_EXTENSIONS = "{rb,rake,erb}"
      STRING_LITERAL = /["']([^"'\n]*)["']/
      MAX_ARGUMENT_BYTES = 2_000
      # A literal that starts a repository-relative audited-input path.
      AUDITED_LITERAL = %r{["'](?:\#\{Rails\.root\}/|\./|(?:\.\./)+)?
        (?:docs|\.devcontainer|\.github|app/views|app/components|package\.json|yarn\.lock)[/"']}x
      DOCS_LITERAL = %r{\A["'](?:\#\{Rails\.root\}/|\./|(?:\.\./)+)?docs[/"']}
      READ_CALL = %r{
        Rails\.root\.(?:join|glob)\(\s*(#{AUDITED_LITERAL})
        | Rails\.root\s*/\s*(#{AUDITED_LITERAL})
        | Pathname(?:\.new)?\(\s*Rails\.root\s*\)\s*\.\s*(?:join|glob)\(\s*(#{AUDITED_LITERAL})
        | (?:File\.(?:read|readlines|foreach|open|binread)|IO\.(?:read|readlines|foreach|binread)|Pathname(?:\.new|\.glob)?
           |Dir\.(?:glob|children|each_child|entries)|Dir)\s*[(\[]\s*(#{AUDITED_LITERAL})
        | File\.(?:join|expand_path)\(\s*(?:(?:Rails\.root|__dir__)\s*,\s*)?(?:["']\.\.(?:/\.\.)*/?["']\s*,\s*)*(#{AUDITED_LITERAL})
      }x
      DATA_EXTENSION = /\.(?:ya?ml|json|jsonl|csv|txt|sql)\z/

      module_function

      # @spec TEST-SUITE-057
      def offenders(root:, policy:)
        files = SCANNED_ROOTS.flat_map { |directory| Dir.glob(File.join(root, directory, "**", "*.#{SCANNED_EXTENSIONS}")) }
        relative = files.map { |path| path.delete_prefix("#{root}/") }.sort
        readers = relative.select { |path| reader?(File.read(File.join(root, path))) }
        reviewed = policy.always_run(readers.select { |path| path.start_with?("spec/") })
        readers.select { |path| path.start_with?(*RUNTIME_ROOTS) || !reviewed.include?(path) }
      end

      # Any read of a non-documentation audited input counts. A docs read counts
      # unless its arguments name only data files; bare directories and
      # wildcards may reach Markdown.
      def reader?(source)
        source.to_enum(:scan, READ_CALL).any? do
          call = Regexp.last_match
          next true unless call.captures.compact.first.match?(DOCS_LITERAL)

          # The argument list opens at the last bracket before the matched
          # literal, so a receiver paren such as Pathname.new(Rails.root) is
          # not mistaken for the call's arguments.
          capture = call.captures.index { |group| group } + 1
          bracket = call[0][0...(call.begin(capture) - call.begin(0))].rindex(/[(\[]/)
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
