# frozen_string_literal: true

module AppleVerification
  module ImageBuild
    # Validates the host disk headroom a build needs before anything is
    # downloaded or installed. The check is read-only: a host that cannot
    # satisfy the recipe is reported, never pruned.
    # @spec APPLE-IMAGE-005
    class Capacity
      Report = Data.define(:satisfied, :detail, :free_disk_gib) do
        def satisfied?
          satisfied
        end
      end

      def self.call(recipe:, shell: AppleVerification::Setup::Shell.new)
        new(recipe: recipe, shell: shell).call
      end

      def initialize(recipe:, shell:)
        @recipe = recipe
        @shell = shell
      end

      def call
        free_disk_gib = read_free_disk_gib
        if free_disk_gib.nil?
          return Report.new(satisfied: false, detail: "the free host disk could not be read with df -g /", free_disk_gib: nil)
        end

        detail = "the host has #{free_disk_gib} GiB free; the build needs #{required_before_build} GiB " \
                 "and leaves #{required_after_build} GiB behind after #{projected_usage} GiB of image and download usage."
        satisfied = free_disk_gib >= required_before_build && (free_disk_gib - projected_usage) >= required_after_build
        Report.new(satisfied: satisfied, detail: detail, free_disk_gib: free_disk_gib)
      end

      private

      attr_reader :recipe, :shell

      def required_before_build
        recipe.capacity.fetch("min_free_disk_gib_before_build")
      end

      def required_after_build
        recipe.capacity.fetch("min_free_disk_gib_after_build")
      end

      def projected_usage
        recipe.capacity.fetch("download_gib") + recipe.disk.fetch("size_gib")
      end

      def read_free_disk_gib
        result = shell.run("df", "-g", "/")
        return nil unless result.success?

        line = result.stdout_lines.find { |row| row.start_with?("/dev/") }
        return nil unless line

        value = line.split[3].to_s
        value.to_i if value.match?(/\A\d+(?:\.\d+)?\z/)
      end
    end
  end
end
