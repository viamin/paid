# frozen_string_literal: true

require "rspec"
require "tmpdir"
require_relative "../../../bin/lib/dev_worker_signing"

RSpec.describe Paid::DevWorkerSigning do
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  let(:root) { Dir.mktmpdir("signing") }
  let(:source) { File.join(root, "replacement") }
  let(:primary) { File.join(root, "tmp/local_secret.txt") }
  let(:destination) { File.join(source, "tmp/local_secret.txt") }
  let(:supervisor) { instance_double(Paid::DevWorkerSupervisor, signing_environment: {}) }
  let(:signing) { described_class.new(root, supervisor) }
  let(:environment) { { "SECRET_KEY_BASE" => "caller-only", "RAILS_MASTER_KEY" => "caller-only" } }
  let(:error) { Paid::WorkerAdmission::AdmissionError }
  let(:digest) { "a" * 64 }

  before do
    FileUtils.mkdir_p([ File.dirname(primary), source ])
    allow(signing).to receive(:probe).and_return(digest)
  end

  after { FileUtils.remove_entry(root) }

  def prepare
    signing.prepare(source, environment)
  end

  def verify
    signing.verify(source, environment, digest)
  end

  it "links the fallback once, removes shell-only signing values and rechecks the same key" do
    File.write(primary, "fixture")
    expect(prepare).to eq(digest)
    expect(prepare).to eq(digest)
    expect(File.readlink(destination)).to eq(primary)
    expect(environment).to be_empty
    expect { verify }.not_to raise_error
  end

  it "uses the observed signing variables for both workspaces without generating a fallback" do
    observed = { "SECRET_KEY_BASE" => "primary", "RAILS_MASTER_KEY" => "fixture" }
    allow(supervisor).to receive(:signing_environment).and_return(observed)
    expect(prepare).to eq(digest)
    expect(signing).to have_received(:probe).with(root, observed)
    expect(signing).to have_received(:probe).with(source, observed)
    expect(File).not_to exist(primary)
    expect(File).not_to exist(destination)
  end

  it "defers before sharing if the primary environment is unavailable or blank" do
    File.write(primary, "fixture")
    allow(supervisor).to receive(:signing_environment).and_return(nil, { "SECRET_KEY_BASE" => " " })
    2.times { expect { prepare }.to raise_error(error, /signing/) }
    expect(File).not_to exist(destination)
    expect(signing).not_to have_received(:probe)
  end

  it "refuses a missing key or a different resolved key before boot" do
    allow(signing).to receive(:probe).and_return("missing", digest, "b" * 64)
    2.times { expect { prepare }.to raise_error(error, /signing/) }
    expect(File).not_to exist(primary)
  end

  it "refuses empty files and preserves a conflicting replacement file" do
    File.write(primary, "")
    expect { prepare }.to raise_error(error, /signing/)
    File.write(primary, "fixture")
    FileUtils.mkdir_p(File.dirname(destination))
    File.write(destination, "original")
    expect { prepare }.to raise_error(error, /signing/)
    expect(File.read(destination)).to eq("original")
  end

  it "rejects a linked primary secret or temporary directory" do
    File.write(File.join(root, "other"), "fixture")
    File.symlink(File.join(root, "other"), primary)
    expect { prepare }.to raise_error(error, /signing/)
    File.unlink(primary)
    File.rename(File.dirname(primary), File.join(root, "external"))
    File.symlink(File.join(root, "external"), File.dirname(primary))
    expect { prepare }.to raise_error(error, /signing/)
  end

  it "refuses to follow the replacement's external temporary directory" do
    File.write(primary, "fixture")
    File.symlink(File.dirname(primary), File.dirname(destination))
    expect { prepare }.to raise_error(error, /temporary/)
  end

  it "checks the original link and file again before launch" do
    File.write(primary, "fixture")
    prepare
    File.unlink(primary)
    expect { verify }.to raise_error(error, /signing/)
    File.symlink(File.join(root, "other"), primary)
    expect { verify }.to raise_error(error, /signing/)
    File.unlink(primary)
    File.rename(File.dirname(primary), File.join(root, "external"))
    File.symlink(File.join(root, "external"), File.dirname(primary))
    expect { verify }.to raise_error(error, /signing/)
  end

  it "defers if the supervisor disappears or either signing digest changes" do
    prepare
    allow(supervisor).to receive(:signing_environment).and_return(nil, {}, {})
    expect { verify }.to raise_error(error, /signing/)
    allow(signing).to receive(:probe).and_return("b" * 64, digest, "b" * 64)
    2.times { expect { verify }.to raise_error(error, /signing/) }
  end

  it "does not expose an external probe failure" do
    allow(signing).to receive(:probe).and_call_original
    allow(Open3).to receive(:capture2).and_raise(Errno::ENOENT, "private")
    expect { prepare }.to raise_error(error, /signing configuration is unavailable/)
  end

  it "requires the recorded digest in both workspaces during cold startup" do
    expect { signing.verify_startup(source, environment, "missing") }.to raise_error(error, /signing/)
    allow(signing).to receive(:probe).and_return(digest, "b" * 64)
    expect { signing.verify_startup(source, environment, digest) }.to raise_error(error, /signing/)
  end
end
