# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Manifest do # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-068
  let(:inputs) { { "Gemfile" => "a" * 64, "Gemfile.lock" => "b" * 64, "vendor/ferrum/ferrum.gemspec" => "c" * 64 } }
  let(:manifest) { { "version" => 1, "project_id" => 19, "repository" => "viamin/paid", "inputs" => inputs, "base_image" => "sha256:#{'d' * 64}", "ruby_version" => "3.4.13", "ruby_abi" => "3.4.0", "platform" => "aarch64-linux", "architecture" => "arm64", "recipe" => "e" * 64 } }

  it "has a deterministic key that changes with vendored dependency content" do
    first = described_class.new(manifest).key
    expect(described_class.new(manifest.deep_dup).key).to eq(first)
    changed = manifest.deep_dup
    changed["inputs"]["vendor/ferrum/ferrum.gemspec"] = "f" * 64
    expect(described_class.new(changed).key).not_to eq(first)
  end

  it "rejects incomplete dependency identities" do
    manifest["inputs"].delete("Gemfile.lock")
    expect { described_class.new(manifest) }.to raise_error(ArgumentError, /Gemfile.lock/)
  end

  it "rejects paths that could escape the checkout" do
    manifest["inputs"]["../other/Gemfile"] = "f" * 64
    expect { described_class.new(manifest) }.to raise_error(ArgumentError, /path/)
  end

  it "rejects input manifests too large for bounded command transport" do
    manifest["extra"] = "x" * 32_768
    expect { described_class.new(manifest) }.to raise_error(ArgumentError, /transport limit/)
  end

  it "verifies real files and refuses a symlink out of the checkout" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile"), "source")
      File.write(File.join(dir, "Gemfile.lock"), "locked")
      data = manifest.merge("inputs" => { "Gemfile" => Digest::SHA256.hexdigest("source"), "Gemfile.lock" => Digest::SHA256.hexdigest("locked") }, "ruby_version" => RUBY_VERSION, "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"), "platform" => Gem::Platform.local.to_s)
      expect(described_class.new(data).verify_checkout!(dir)).to be(true)
      File.unlink(File.join(dir, "Gemfile"))
      File.symlink("/etc/hosts", File.join(dir, "Gemfile"))
      expect { described_class.new(data).verify_checkout!(dir) }.to raise_error(ArgumentError, /input/)
    end
  end
end
