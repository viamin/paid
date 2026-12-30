# frozen_string_literal: true

require "spec_helper"
require "digest"
require "zip"
require_relative "../../../app/services/closeout_verifications/hosted_ci_artifact"

RSpec.describe CloseoutVerifications::HostedCiArtifact, :no_db do
  def archive(entries)
    Zip::OutputStream.write_buffer do |stream|
      entries.each do |name, contents|
        stream.put_next_entry(name)
        stream.write(contents)
      end
    end.string
  end

  def read(bytes, entries: [ "report.json" ], **options)
    described_class.read(bytes: bytes, expected_digest: Digest::SHA256.hexdigest(bytes), entries: entries,
      deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5, **options)
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "returns only requested bytes without extracting other archive entries" do
    bytes = archive("report.json" => "{\"passed\":3}", "coverage/data.json" => "ignored")

    expect(read(bytes)).to eq("report.json" => "{\"passed\":3}")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects bytes that do not match the provider digest" do
    expect { read(archive("report.json" => "{}"), expected_digest: "a" * 64) }
      .to raise_error(described_class::Error, "artifact_digest_mismatch")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects missing requested evidence instead of treating the archive as a pass" do
    expect { read(archive("other.json" => "{}")) }
      .to raise_error(described_class::Error, "artifact_entries_missing")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects unsafe paths even when they are not requested" do
    bytes = archive("report.json" => "{}", "aa/unsafe.json" => "ignored").gsub("aa/unsafe.json", "../unsafe.json")

    expect { read(bytes) }.to raise_error(described_class::Error, "artifact_entry_unsafe")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects duplicate central directory entries rather than silently choosing one" do
    bytes = archive("one.json" => "first", "two.json" => "second").gsub("two.json", "one.json")

    expect { read(bytes, entries: [ "one.json" ]) }.to raise_error(described_class::Error, "artifact_entries_duplicate")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "bounds compressed bytes, entry count and expanded entry bytes" do
    bytes = archive("report.json" => "x" * 1024)
    stub_const("#{described_class}::MAX_ARCHIVE_BYTES", 16)
    expect { read(bytes) }.to raise_error(described_class::Error, "artifact_size_exceeded")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects excessive entry counts before reading evidence" do
    stub_const("#{described_class}::MAX_ENTRIES", 1)
    expect { read(archive("report.json" => "{}", "other.json" => "{}")) }
      .to raise_error(described_class::Error, "artifact_entries_exceeded")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects oversized expanded data even when the compressed artifact is small" do
    stub_const("#{described_class}::MAX_ENTRY_BYTES", 16)
    expect { read(archive("report.json" => "x" * 1024)) }
      .to raise_error(described_class::Error, "artifact_entry_size_exceeded")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "bounds the combined expanded size of all archive entries" do
    stub_const("#{described_class}::MAX_TOTAL_BYTES", 16)
    expect { read(archive("report.json" => "x" * 10, "other.json" => "y" * 10)) }
      .to raise_error(described_class::Error, "artifact_size_exceeded")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects encrypted entries rather than attempting to decrypt evidence" do
    bytes = archive("report.json" => "{}")
    central = bytes.index("PK\x01\x02".b)
    bytes[central + 8, 2] = [ 1 ].pack("v")

    expect { read(bytes) }.to raise_error(described_class::Error, "artifact_entry_unsafe")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects symbolic links even when the name looks like a requested JSON file" do
    bytes = archive("report.json" => "outside.json")
    central = bytes.index("PK\x01\x02".b)
    bytes.setbyte(central + 5, 3)
    bytes[central + 38, 4] = [ 0o120777 << 16 ].pack("V")

    expect { read(bytes) }.to raise_error(described_class::Error, "artifact_entry_unsafe")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "rejects evidence with a mismatched expanded-data checksum" do
    bytes = archive("report.json" => "{}")
    central = bytes.index("PK\x01\x02".b)
    bytes[central + 16, 4] = [ 0 ].pack("V")

    expect { read(bytes) }.to raise_error(described_class::Error, "artifact_invalid")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "uses the shared deadline instead of giving each read a new allowance" do
    expect { read(archive("report.json" => "{}"), deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1) }
      .to raise_error(described_class::Error, "artifact_deadline_exceeded")
  end

  # @spec HOSTED-CI-EVIDENCE-004
  it "normalizes corrupt ZIP failures without exposing archive contents" do
    expect { read("not a ZIP: private fixture marker") }
      .to raise_error(described_class::Error, "artifact_invalid")
  end
end
