# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../support/exec_tmpdir"

# @spec REPO-SECRET-SCAN-003
RSpec.describe "bin/install-gitleaks" do # rubocop:disable RSpec/DescribeClass
  include ExecTmpdir

  let(:directory) { Dir.mktmpdir("gitleaks-installer", exec_tmpdir) }
  let(:tools) { File.join(directory, "tools") }
  let(:scratch) { File.join(directory, "scratch with spaces") }
  let(:installation) { File.join(directory, "installed") }
  let(:version) { File.read(File.expand_path("../../bin/install-gitleaks", __dir__))[/^version="([^"]+)"$/, 1] }
  let(:binary) { File.join(installation, "gitleaks-v#{version}") }

  before do
    FileUtils.mkdir_p([ tools, scratch, installation ])
    stub_tool("curl", 'exit "${DOWNLOAD_STATUS:-0}"')
    stub_tool("sha256sum", 'cat >/dev/null; exit "${CHECKSUM_STATUS:-0}"')
    stub_tool("tar", <<~SH)
      printf '#!/bin/sh\nprintf "#{version}\\n"\n' > "$4/gitleaks"
      chmod +x "$4/gitleaks"
    SH
  end

  after { FileUtils.remove_entry(directory) }

  it "removes temporary files after a successful install and keeps the cached binary" do
    output, error, status = install

    expect(status.success?).to be(true), error
    expect(output.strip).to eq(binary)
    expect(File.executable?(binary)).to be(true)
    expect(Dir.children(scratch)).to be_empty

    _output, error, status = install("DOWNLOAD_STATUS" => "22")
    expect(status.success?).to be(true), error
    expect(Dir.children(scratch)).to be_empty
  end

  it "cleans up and preserves download failure status" do
    _output, _error, status = install("DOWNLOAD_STATUS" => "22")

    expect(status.exitstatus).to eq(22)
    expect(Dir.children(scratch)).to be_empty
    expect(File.exist?(binary)).to be(false)
  end

  it "cleans up and rejects a checksum mismatch" do
    _output, _error, status = install("CHECKSUM_STATUS" => "1")

    expect(status.exitstatus).to eq(1)
    expect(Dir.children(scratch)).to be_empty
    expect(File.exist?(binary)).to be(false)
  end

  def stub_tool(name, body)
    path = File.join(tools, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
  end

  def install(overrides = {})
    environment = {
      "PATH" => "#{tools}:#{ENV.fetch('PATH')}",
      "TMPDIR" => scratch,
      "GITLEAKS_INSTALL_DIR" => installation
    }.merge(overrides)
    Open3.capture3(environment, File.expand_path("../../bin/install-gitleaks", __dir__))
  end
end
