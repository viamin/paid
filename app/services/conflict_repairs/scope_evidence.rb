# frozen_string_literal: true

module ConflictRepairs
  # Builds complete, bounded classification evidence from immutable Git trees.
  # Paths whose result tree identities match the integration base are proven base imports;
  # only the remaining paths need model classification and repair-side patches.
  # @spec AUTO-MERGE-013 AUTO-MERGE-015
  class ScopeEvidence
    MAX_INVENTORY_CHARS = 30_000
    MAX_EVIDENCE_CHARS = 30_000
    MAX_PATCH_CHARS = 4_000
    MIN_PATCH_CHARS = 200
    UNTRUSTWORTHY_PATH_PATTERN = /[\u0000-\u001F\u007F]/
    NO_PATCH_NOTE = "no textual patch available (binary file or omitted by the compare API)"
    MODIFIED_MARKER = "base-import-modified"
    AUTHORED_MARKER = "authored-candidate"

    def initialize(repair_comparison:, pre_run_tree:, integration_base_tree:, result_tree:)
      @repair_comparison = repair_comparison
      @pre_run_tree = pre_run_tree
      @integration_base_tree = integration_base_tree
      @result_tree = result_tree
    end

    def result_paths
      @result_paths ||= changed_paths(pre_run_tree, result_tree)
    end

    def base_import_paths
      @base_import_paths ||= changed_paths(pre_run_tree, integration_base_tree)
    end

    def verified_base_import_paths
      @verified_base_import_paths ||= result_paths.select do |path|
        integration_base_tree.key?(path) && result_tree[path] == integration_base_tree[path]
      end
    end

    def prompt_variables
      { result_count: result_paths.size, result_inventory: result_inventory_section,
        candidate_count: candidate_paths.size, candidate_evidence: candidate_evidence_section }
    end

    def coverage_failure
      untrustworthy_path_failure || inventory_overflow_failure || evidence_overflow_failure
    end

    private

    attr_reader :integration_base_tree, :pre_run_tree, :repair_comparison, :result_tree

    def candidate_paths
      @candidate_paths ||= result_paths - verified_base_import_paths
    end

    def result_inventory_section
      lines = candidate_paths.map { |path| "- #{path} [#{marker_for(path)}]" }
      lines.join("\n").presence || "(no paths require classification; every changed path is a mechanically verified base import)"
    end

    def marker_for(path)
      base_import_paths.include?(path) ? MODIFIED_MARKER : AUTHORED_MARKER
    end

    def candidate_evidence_section
      return "None: every changed path is a mechanically verified base import." if candidate_paths.empty?

      candidate_evidence_for(candidate_patch_share)
    end

    def candidate_evidence_for(patch_share)
      candidate_paths.map { |path| candidate_entry(path, patch_share) }.join("\n\n")
    end

    def candidate_entry(path, patch_share)
      file = repair_files_by_path[path] || { filename: path, sha: result_tree[path], status: status_for(path) }
      <<~ENTRY
        #{path} [#{marker_for(path)}]
        status: #{status_line(file)}#{rename_note(file)}
        #{patch_segment("repair-side patch", file, patch_share)}
      ENTRY
    end

    def patch_segment(label, file, budget)
      patch = file_value(file, :patch).to_s
      return "#{label}: #{NO_PATCH_NOTE}" if patch.blank?
      return "#{label}: omitted from this bounded entry (entry budget exhausted)" if budget.to_i <= 0

      excerpt = patch[0, budget]
      if excerpt.length < patch.length
        "#{label} (excerpt: first #{excerpt.length} of #{patch.length} characters):\n#{excerpt}\n[excerpt ends]"
      else
        "#{label}:\n#{patch}"
      end
    end

    def candidate_patch_share
      return @candidate_patch_share if defined?(@candidate_patch_share)

      @candidate_patch_share = if evidence_fits?(MAX_PATCH_CHARS)
        MAX_PATCH_CHARS
      elsif patch_evidence_required? && evidence_fits?(minimum_patch_share)
        largest_fitting_patch_share
      elsif !patch_evidence_required? && evidence_fits?(0)
        0
      end
    end

    def evidence_fits?(patch_share)
      candidate_evidence_for(patch_share).length <= MAX_EVIDENCE_CHARS
    end

    def first_unfitting_patch_share
      (minimum_patch_share..MAX_PATCH_CHARS).bsearch { |patch_share| !evidence_fits?(patch_share) }
    end

    def largest_fitting_patch_share
      # Rendered size is not strictly monotonic where an excerpt reaches a patch's end, so confirm
      # the binary-search estimate and step back if a label transition selected an oversized entry.
      patch_share = first_unfitting_patch_share - 1
      return patch_share if evidence_fits?(patch_share)

      patch_share.downto(minimum_patch_share).find { |share| evidence_fits?(share) }
    end

    def minimum_patch_share
      @minimum_patch_share ||= candidate_paths.map do |path|
        [ file_value(repair_files_by_path[path], :patch).to_s.length, MIN_PATCH_CHARS ].min
      end.max || 0
    end

    def patch_evidence_required? = minimum_patch_share.positive?

    def untrustworthy_path_failure
      offenders = (candidate_paths + previous_filenames).count { |value| value.match?(UNTRUSTWORTHY_PATH_PATTERN) }
      return unless offenders.positive?

      "Scope assessment input evidence was incomplete: #{offenders} path #{'value'.pluralize(offenders)} " \
        "contained control characters or line breaks that could forge inventory lines"
    end

    def inventory_overflow_failure
      return unless result_inventory_section.length > MAX_INVENTORY_CHARS

      "Scope assessment input evidence was incomplete: the complete classification inventory " \
        "(#{candidate_paths.size} #{'path'.pluralize(candidate_paths.size)}) exceeded the bounded " \
        "inventory budget of #{MAX_INVENTORY_CHARS} characters"
    end

    def evidence_overflow_failure
      return unless candidate_paths.any?
      return if candidate_patch_share

      "Scope assessment input evidence was incomplete: #{candidate_paths.size} unverified " \
        "#{'path'.pluralize(candidate_paths.size)} exceeded the bounded diff-evidence budget of " \
        "#{MAX_EVIDENCE_CHARS} characters; refusing to omit path evidence the response must classify"
    end

    def repair_files
      @repair_files ||= Array(repair_comparison[:files] || repair_comparison["files"])
    end

    def repair_files_by_path
      @repair_files_by_path ||= repair_files.filter_map { |file| path_of(file) ? [ path_of(file), file ] : nil }.to_h
    end

    def previous_filenames
      repair_files.filter_map { |file| file_value(file, :previous_filename).presence }
    end

    def changed_paths(before, after)
      (before.keys | after.keys).select { |path| before[path] != after[path] }.sort
    end

    def status_for(path)
      return "removed" unless result_tree.key?(path)
      return "added" unless integration_base_tree.key?(path)

      "modified"
    end

    def path_of(file) = file_value(file, :filename).to_s.presence

    def file_value(file, key) = file && (file[key] || file[key.to_s])

    def status_line(file)
      "#{file_value(file, :status).presence || 'unknown'}, " \
        "+#{file_value(file, :additions).to_i}/-#{file_value(file, :deletions).to_i}"
    end

    def rename_note(file)
      previous = file_value(file, :previous_filename).presence
      previous ? "; renamed from #{previous}" : ""
    end
  end
end
