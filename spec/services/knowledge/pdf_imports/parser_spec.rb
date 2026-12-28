# frozen_string_literal: true

require "rails_helper"

RSpec.describe Knowledge::PdfImports::Parser do
  let(:file) do
    instance_double(
      ActionDispatch::Http::UploadedFile,
      original_filename: "modern_css.pdf",
      tempfile: StringIO.new("pdf")
    )
  end

  it "extracts normalized page text and title metadata" do
    page = instance_double(HexaPDF::Type::Page, extract_text: "  CSS\n\nLayouts\t\tand spacing  ")
    pages = [ page ]
    metadata = double(title: "Modern CSS")
    document = instance_double(HexaPDF::Document, pages: pages, metadata: metadata)

    allow(HexaPDF::Document).to receive(:new).and_return(document)

    document = described_class.call(file: file)

    expect(document.title).to eq("Modern CSS")
    expect(document.page_count).to eq(1)
    expect(document.pages).to eq([ { number: 1, text: "CSS\n\nLayouts and spacing" } ])
    expect(document.source_name).to eq("modern_css.pdf")
  end

  it "raises when the PDF has no extractable text" do
    page = instance_double(HexaPDF::Type::Page, extract_text: "   ")
    pages = [ page ]
    document = instance_double(HexaPDF::Document, pages: pages)

    allow(HexaPDF::Document).to receive(:new).and_return(document)

    expect {
      described_class.call(file: file)
    }.to raise_error(Knowledge::PdfImports::ImportError, "The PDF did not contain extractable text.")
  end

  it "wraps HexaPDF errors as import errors" do
    allow(HexaPDF::Document).to receive(:new).and_raise(HexaPDF::MalformedPDFError, "bad object")

    expect {
      described_class.call(file: file)
    }.to raise_error(Knowledge::PdfImports::ImportError, /Could not read PDF: PDF malformed/)
  end

  it "re-raises non-HexaPDF errors" do
    error = ArgumentError.new("wrong number of arguments")
    allow(HexaPDF::Document).to receive(:new).and_raise(error)

    expect {
      described_class.call(file: file)
    }.to raise_error(error)
  end
end
