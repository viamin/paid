# frozen_string_literal: true

require "pdf/reader"
require "timeout"

module Knowledge
  module PdfImports
    class Parser
      # Bounds PDF::Reader::Page#text against untrusted PDFs that nest form
      # XObjects to force exponential re-rendering work (GHSA-c435-jmvx-qpw9,
      # unpatched as of pdf-reader 2.17.0).
      PAGE_TEXT_TIMEOUT_SECONDS = 10

      ParsedDocument = Struct.new(:title, :page_count, :pages, :source_name, keyword_init: true)

      def initialize(file:)
        @file = file
      end

      def self.call(...)
        new(...).call
      end

      def call
        io = source_io
        reader = PDF::Reader.new(io)
        pages = reader.pages.map.with_index(1) do |page, page_number|
          text = normalize_text(extract_text(page))
          next if text.blank?

          { number: page_number, text: text }
        end.compact

        raise ImportError, "The PDF did not contain extractable text." if pages.empty?

        ParsedDocument.new(
          title: normalized_title(reader),
          page_count: reader.page_count,
          pages: pages,
          source_name: source_name
        )
      rescue PDF::Reader::MalformedPDFError, PDF::Reader::EncryptedPDFError,
        PDF::Reader::UnsupportedFeatureError => e
        raise ImportError, "Could not read PDF: #{e.message}"
      rescue Timeout::Error
        raise ImportError, "Could not read PDF: text extraction exceeded the time limit."
      rescue ArgumentError => e
        raise unless pdf_reader_error?(e)

        raise ImportError, "Could not read PDF: #{e.message}"
      ensure
        io&.rewind if io.respond_to?(:rewind)
      end

      private

      attr_reader :file

      def extract_text(page)
        Timeout.timeout(PAGE_TEXT_TIMEOUT_SECONDS) { page.text }
      end

      def source_io
        io = file.respond_to?(:tempfile) ? file.tempfile : file
        io.rewind if io.respond_to?(:rewind)
        io
      end

      def source_name
        file.respond_to?(:original_filename) ? file.original_filename.to_s : "document.pdf"
      end

      def normalized_title(reader)
        raw_title = reader.info&.[](:Title) || reader.info&.[]("Title")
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

      def pdf_reader_error?(error)
        error.backtrace_locations&.first&.path&.include?("/pdf/reader")
      end
    end
  end
end
