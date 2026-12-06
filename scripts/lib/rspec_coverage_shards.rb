# frozen_string_literal: true

require "json"

module Paid
  module RspecCoverageShards
    module_function

    # @spec TEST-SUITE-004
    def validate(files:, count:, indices: nil)
      raise ArgumentError, "invalid shard count" unless count.positive?

      indices = (0...count).to_a if indices.nil?
      unless indices.is_a?(Array) && indices.all? { |index| index.is_a?(Integer) && index.between?(0, count - 1) } && indices.uniq == indices
        raise ArgumentError, "invalid coverage shard indices"
      end
      raise ArgumentError, "expected #{indices.size} coverage reports" unless files.size == indices.size

      names = files.map { |file| shard_name(file) }
      expected = indices.map { |index| "RSpec shard #{index + 1}/#{count}" }
      raise ArgumentError, "coverage shards missing, duplicate or unexpected" unless names.sort == expected.sort

      files
    rescue JSON::ParserError => error
      raise ArgumentError, "malformed coverage report: #{error.message}"
    end

    # @spec TEST-SUITE-005
    def collate(files:, count:, indices: nil)
      validate(files:, count:, indices:)
      return if files.empty?
      require "simplecov"
      SimpleCov.collate(files, "rails", ignore_timeout: true) do
        minimum_coverage(indices.nil? ? 80 : 0)
        skip "/spec/"
        skip "/config/"
        skip "/vendor/"
      end
    end

    def shard_name(file)
      results = JSON.parse(File.read(file))
      raise ArgumentError, "invalid coverage report #{file}" unless results.is_a?(Hash)

      names = results.keys.grep(/\ARSpec shard /)
      raise ArgumentError, "expected one shard identity in #{file}" unless names.one?

      payload = results.fetch(names.first)
      coverage = payload.is_a?(Hash) && payload["coverage"]
      raise ArgumentError, "empty coverage report #{file}" unless coverage.is_a?(Hash) && !coverage.empty?

      names.first
    end
  end
end
