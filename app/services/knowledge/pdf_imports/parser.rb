# frozen_string_literal: true

require "hexapdf"

module Knowledge
  module PdfImports
    class Parser
      ParsedDocument = Struct.new(:title, :page_count, :pages, :source_name, keyword_init: true)

      def initialize(file:)
        @file = file
      end

      def self.call(...)
        new(...).call
      end

      def call
        io = source_io
        document = HexaPDF::Document.new(io: io)
        pages = document.pages.each_with_index.filter_map do |page, page_index|
          text = normalize_text(page.extract_text)
          next if text.blank?

          { number: page_index + 1, text: text }
        end

        raise ImportError, "The PDF did not contain extractable text." if pages.empty?

        ParsedDocument.new(
          title: normalized_title(document),
          page_count: document.pages.count,
          pages: pages,
          source_name: source_name
        )
      rescue HexaPDF::Error => e
        raise ImportError, "Could not read PDF: #{e.message}"
      ensure
        io&.rewind if io.respond_to?(:rewind)
      end

      private

      attr_reader :file

      def source_io
        io = file.respond_to?(:tempfile) ? file.tempfile : file
        io.rewind if io.respond_to?(:rewind)
        io
      end

      def source_name
        file.respond_to?(:original_filename) ? file.original_filename.to_s : "document.pdf"
      end

      def normalized_title(document)
        raw_title = document.metadata.title
        raw_title.to_s.strip.presence || File.basename(source_name, ".*").tr("_-", " ").squish.titleize
      end

      def normalize_text(text)
        text.to_s
          .encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
          .gsub(/\u0000/, "")
          .gsub(/\r\n?/, "\n")
          .gsub(/[ \t]+/, " ")
          .gsub(/\n{3,}/, "\n\n")
          .strip
      end
    end
  end
end
