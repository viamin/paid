# frozen_string_literal: true

require "digest"

module Paid
  module RspecShards
    IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    module_function

    def eligible?(path)
      path.start_with?("spec/") && path.end_with?("_spec.rb") &&
        !path.start_with?("spec/system/", "spec/performance/")
    end

    # @spec TEST-SUITE-001
    def partition(root:, count:)
      inventory = Dir.glob("spec/**/*_spec.rb", base: root)
        .select { |path| eligible?(path) }
        .to_h { |path| [ path, File.size(File.join(root, path)) ] }
      partition_inventory(inventory:, count:)
    end

    # Provider-backed blob sizes and local file sizes use one partition contract.
    # @spec TEST-SUITE-001 @spec HOSTED-CI-EVIDENCE-005
    def partition_inventory(inventory:, count:)
      raise ArgumentError, "shard count must be a positive integer" unless count.is_a?(Integer) && count.positive?
      unless inventory.is_a?(Hash) && inventory.all? { |path, size|
        path.is_a?(String) && eligible?(path) &&
          path.split("/", -1).none? { |part| part.empty? || part == "." || part == ".." } &&
          !path.include?("\\") && !path.match?(/[[:cntrl:]]/) &&
          size.is_a?(Integer) && size >= 0
      }
        raise ArgumentError, "invalid spec inventory"
      end

      shards = Array.new(count) { [] }
      sizes = Array.new(count, 0)
      files = inventory.keys.sort_by { |path| [ -inventory.fetch(path), path ] }
      files.each do |path|
        index = sizes.each_index.min_by { |i| [ sizes[i], i ] }
        shards[index] << path
        sizes[index] += inventory.fetch(path)
      end
      shards.map(&:sort)
    end

    # @spec TEST-SUITE-002
    def select(root:, count:, index:)
      raise ArgumentError, "shard index out of range" unless index.between?(0, count - 1)

      partition(root:, count:).fetch(index).tap do |files|
        raise ArgumentError, "selected shard is empty" if files.empty?
      end
    end
  end
end
