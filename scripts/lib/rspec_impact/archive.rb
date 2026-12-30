# frozen_string_literal: true

require "zip"
require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module Archive
      MAX_ENTRIES = 10_000
      CHUNK_BYTES = 64 * 1024
      FILE_TYPES = [ 0, 0o100000, 0o040000 ].freeze

      module_function

      # @spec TEST-SUITE-033
      def extract(path, destination, expected)
        RspecImpact.check(File.size(path).between?(1, LIMIT), "invalid_archive")
        count = Zip::File.count_entries(path)
        RspecImpact.check(count.between?(1, MAX_ENTRIES), "invalid_archive")

        bytes = Zip::File.open(path) do |archive|
          entries = archive.entries
          # RubyZip may collapse duplicate names while loading the directory.
          RspecImpact.check(entries.size == count && entries.map(&:name).uniq.size == count, "invalid_archive")
          File.open(path, "rb") do |source|
            entries.each { |entry| validate_entry(source, entry) }
          end
          read_entry(entries.find { |entry| entry.name == expected })
        end
        File.binwrite(destination, bytes)
      rescue Zip::Error, Zlib::Error, SystemCallError, IOError, ArgumentError, RangeError
        raise Unavailable, "invalid_archive"
      end

      def validate_entry(source, entry)
        name = entry.name
        type = (entry.external_file_attributes >> 16) & 0o170000
        RspecImpact.check(FILE_TYPES.include?(type) && !entry.symlink?, "invalid_archive")
        RspecImpact.check(!name.start_with?("/") && !name.split("/").include?(".."), "invalid_archive")

        # RubyZip normalizes backslashes. Compare the raw local filename with
        # the central directory name before accepting any entry.
        offset = entry.local_header_offset
        header = source.pread(Zip::LOCAL_ENTRY_STATIC_HEADER_LENGTH, offset)
        length = header.unpack1("v", offset: 26)
        RspecImpact.check(header.start_with?("PK\x03\x04".b) && length == name.bytesize, "invalid_archive")
        raw_name = source.pread(length, offset + Zip::LOCAL_ENTRY_STATIC_HEADER_LENGTH)
        RspecImpact.check(raw_name == name.b, "invalid_archive")
      end

      def read_entry(entry)
        RspecImpact.check(entry&.file? && !entry.encrypted? && entry.size.between?(0, LIMIT), "invalid_archive")
        bytes = +"".b
        entry.get_input_stream do |stream|
          while (chunk = stream.read(CHUNK_BYTES))
            bytes << chunk
            RspecImpact.check(bytes.bytesize <= LIMIT, "invalid_archive")
          end
        end
        RspecImpact.check(bytes.bytesize == entry.size && Zlib.crc32(bytes) == entry.crc, "invalid_archive")
        bytes
      end
    end
  end
end
