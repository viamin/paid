# frozen_string_literal: true

module Paid
  module RspecImpact
    module DocumentInputs
      module_function

      # @spec TEST-SUITE-057
      def call(root:, revisions:, paths:)
        paths.select do |path|
          next false unless path.start_with?("docs/intent/") && path.end_with?(".md")

          entries = revisions.map do |revision|
            RspecImpact.git(root, "--literal-pathspecs", "ls-tree", "-z", "-l", revision, "--", path)
          end.reject(&:empty?)
          entries.any? && entries.all? { |entry| regular_text?(root, path, entry) }
        end
      end

      def regular_text?(root, path, entry)
        metadata, filename = entry.delete_suffix("\0").split("\t", 2)
        mode, type, oid, size = metadata.split
        return false unless filename == path && mode == "100644" && type == "blob" &&
          size.to_i.between?(1, 1024 * 1024)

        content = RspecImpact.git(root, "cat-file", "blob", oid).force_encoding(Encoding::UTF_8)
        content.valid_encoding? && !content.include?("\0")
      end
    end
  end
end
