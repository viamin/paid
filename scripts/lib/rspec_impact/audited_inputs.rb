# frozen_string_literal: true

module Paid
  module RspecImpact
    # Committed non-code inputs whose every RSpec reader is always-run, so they
    # never require full scope on their own.
    module AuditedInputs
      MAX_BYTES = 1024 * 1024
      WORKFLOW = %r{\A\.github/workflows/[^/]+\.ya?ml\z}
      LOCAL_WORKFLOW_CALL = %r{^\s*(?:-\s*)?uses:\s*["']?\./(\.github/workflows/[^\s"'@#]+)}
      JAVASCRIPT_MANIFESTS = %w[package.json yarn.lock].freeze

      module_function

      # @spec TEST-SUITE-057
      def call(root:, revisions:, paths:, policy:)
        excluded = verification_workflows(root, revisions, policy)
        paths.select do |path|
          if documentation?(path)
            entries(root, revisions, path).then { |found| found.any? && found.all? { |entry| regular_text?(root, path, entry) } }
          elsif non_code?(path) && !excluded.include?(path)
            entries(root, revisions, path).then { |found| found.any? && found.all? { |entry| regular_file?(path, entry) } }
          else
            false
          end
        end
      end

      def documentation?(path) = path.start_with?("docs/") && path.end_with?(".md")

      def non_code?(path)
        path.start_with?(".devcontainer/") || path.match?(WORKFLOW) || JAVASCRIPT_MANIFESTS.include?(path)
      end

      # Workflows that run, produce or publish RSpec verification, including any
      # workflow they call locally, at either revision.
      def verification_workflows(root, revisions, policy)
        required = policy.workflows.keys
        called = revisions.flat_map do |revision|
          required.flat_map do |workflow|
            source = RspecImpact.git(root, "--literal-pathspecs", "ls-tree", "--name-only", revision, "--", workflow).empty? ? "" :
              RspecImpact.git(root, "show", "#{revision}:#{workflow}")
            source.scan(LOCAL_WORKFLOW_CALL).flatten
          end
        end
        (required + [ PUBLISHER ] + called).uniq
      end

      def entries(root, revisions, path)
        revisions.map do |revision|
          RspecImpact.git(root, "--literal-pathspecs", "ls-tree", "-z", "-l", revision, "--", path)
        end.reject(&:empty?)
      end

      def metadata(path, entry)
        fields, filename = entry.delete_suffix("\0").split("\t", 2)
        mode, type, oid, size = fields.split
        [ mode, oid ] if filename == path && type == "blob" && size.to_i.between?(0, MAX_BYTES)
      end

      def regular_file?(path, entry)
        mode, = metadata(path, entry)
        %w[100644 100755].include?(mode)
      end

      def regular_text?(root, path, entry)
        mode, oid = metadata(path, entry)
        return false unless mode == "100644"

        content = RspecImpact.git(root, "cat-file", "blob", oid).force_encoding(Encoding::UTF_8)
        content.valid_encoding? && !content.include?("\0")
      end
    end
  end
end
