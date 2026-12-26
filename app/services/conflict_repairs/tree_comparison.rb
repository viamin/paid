# frozen_string_literal: true

module ConflictRepairs
  # Builds complete pre-run-to-result path evidence from Git trees. GitHub's
  # compare endpoint limits file listings to 300 paths, while a complete tree
  # lets scope assessment distinguish base imports from repair edits.
  # @spec AUTO-MERGE-013 AUTO-MERGE-015
  class TreeComparison
    def self.call(...) = new(...).call

    def initialize(pre_run_tree:, result_tree:, repair_comparison:)
      @pre_run_tree = pre_run_tree
      @result_tree = result_tree
      @repair_comparison = repair_comparison
    end

    def call
      { files: changed_paths.map { |path| file_for(path) } }
    end

    private

    attr_reader :pre_run_tree, :result_tree, :repair_comparison

    def changed_paths
      (pre_run_tree.keys | result_tree.keys).select { |path| pre_run_tree[path] != result_tree[path] }.sort
    end

    def file_for(path)
      (repair_files_by_path[path] || {}).merge(filename: path, sha: result_tree[path], status: status_for(path))
    end

    def repair_files_by_path
      @repair_files_by_path ||= Array(repair_comparison[:files] || repair_comparison["files"]).to_h do |file|
        [ file[:filename] || file["filename"], file ]
      end
    end

    def status_for(path)
      return "removed" unless result_tree.key?(path)
      return "added" unless pre_run_tree.key?(path)

      "modified"
    end
  end
end
