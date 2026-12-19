# frozen_string_literal: true

require "digest"
require "stringio"
require "timeout"
require "zip"

module CloseoutVerifications
  # Reads evidence bytes only. Repository paths are never extracted or executed.
  class HostedCiArtifact
    IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    class Error < StandardError; end

    MAX_ARCHIVE_BYTES = 32 * 1024 * 1024
    MAX_ENTRY_BYTES = 32 * 1024 * 1024
    MAX_TOTAL_BYTES = 64 * 1024 * 1024
    MAX_ENTRIES = 32
    READ_CHUNK_BYTES = 64 * 1024

    def self.read(...) = new(...).read

    def initialize(bytes:, expected_digest:, entries:, deadline:)
      @bytes = bytes
      @expected_digest = expected_digest
      @requested_entries = entries
      @deadline = deadline
    end

    # @spec HOSTED-CI-EVIDENCE-004
    def read
      validate_request!
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Error, "artifact_deadline_exceeded" unless remaining.positive?

      Timeout.timeout(remaining) do
        count = Zip::File.count_entries(StringIO.new(bytes))
        raise Error, "artifact_entries_exceeded" unless count.between?(1, MAX_ENTRIES)

        result = nil
        Zip::File.open_buffer(StringIO.new(bytes)) do |archive|
          raise Error, "artifact_entries_duplicate" unless archive.size == count

          validate_entries!(archive)
          missing = requested_entries - archive.entries.map(&:name)
          raise Error, "artifact_entries_missing" unless missing.empty?

          result = requested_entries.to_h { |name| [ name, read_entry(archive.get_entry(name)) ] }
        end
        result
      end
    rescue Timeout::Error
      raise Error, "artifact_deadline_exceeded"
    rescue Zip::Error, Zlib::Error, EOFError
      raise Error, "artifact_invalid"
    end

    private

    attr_reader :bytes, :expected_digest, :requested_entries, :deadline

    def validate_request!
      unless bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_ARCHIVE_BYTES)
        raise Error, "artifact_size_exceeded"
      end
      unless expected_digest.is_a?(String) && expected_digest.match?(/\A[0-9a-f]{64}\z/) &&
          Digest::SHA256.hexdigest(bytes) == expected_digest
        raise Error, "artifact_digest_mismatch"
      end
      unless requested_entries.is_a?(Array) && requested_entries.size.between?(1, MAX_ENTRIES) &&
          requested_entries.uniq == requested_entries && requested_entries.all? { |name| safe_name?(name) && !name.end_with?("/") }
        raise Error, "artifact_entry_unsafe"
      end
      raise Error, "artifact_deadline_exceeded" unless deadline.is_a?(Numeric) && deadline.finite?
    end

    def validate_entries!(archive)
      total = 0
      archive.each do |entry|
        unless safe_name?(entry.name) && !entry.encrypted? && (entry.file? || entry.directory?)
          raise Error, "artifact_entry_unsafe"
        end
        raise Error, "artifact_entry_size_exceeded" unless entry.size.between?(0, MAX_ENTRY_BYTES)

        total += entry.size
        raise Error, "artifact_size_exceeded" if total > MAX_TOTAL_BYTES
      end
    end

    def safe_name?(name)
      return false unless name.is_a?(String) && name.valid_encoding? && !name.empty?
      return false if name.start_with?("/") || name.match?(/\A[A-Za-z]:|[[:cntrl:]\\]/)

      name.delete_suffix("/").split("/", -1).none? { |part| part.empty? || part == "." || part == ".." }
    end

    def read_entry(entry)
      raise Error, "artifact_entry_unsafe" unless entry.file?

      body = +"".b
      entry.get_input_stream do |stream|
        while (chunk = stream.read(READ_CHUNK_BYTES))
          body << chunk
          raise Error, "artifact_entry_size_exceeded" if body.bytesize > MAX_ENTRY_BYTES
        end
      end
      unless body.bytesize == entry.size && Zlib.crc32(body) == entry.crc
        raise Error, "artifact_invalid"
      end
      body
    end
  end
end
