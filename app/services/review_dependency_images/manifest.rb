# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"

module ReviewDependencyImages
  # Also loaded by the isolated checkout verifier without Rails.
  # @spec CONTAINER-RUNTIME-056 CONTAINER-RUNTIME-060
  class Manifest
    BUNDLE_PATH = "/opt/paid-review-dependencies/bundle"
    HEX = /\A[0-9a-f]{64}\z/
    attr_reader :data

    def initialize(data)
      raise ArgumentError, "Dependency manifest must be an object" unless data.is_a?(Hash)
      raise ArgumentError, "Dependency manifest exceeds the transport limit" if JSON.generate(data).bytesize > 32_768

      @data = data
      raise ArgumentError, "Unsupported dependency manifest" unless data["version"] == 1
      %w[project_id repository ruby_version ruby_abi platform architecture].each do |field|
        raise ArgumentError, "Missing #{field}" if data[field].to_s.empty?
      end
      raise ArgumentError, "Invalid base image" unless data["base_image"].to_s.match?(/\Asha256:[0-9a-f]{64}\z/)
      raise ArgumentError, "Invalid recipe" unless HEX.match?(data["recipe"].to_s)
      inputs = data.fetch("inputs")
      raise ArgumentError, "Dependency inputs must be an object" unless inputs.is_a?(Hash)
      %w[Gemfile Gemfile.lock].each { |path| raise ArgumentError, "Missing #{path}" unless inputs.key?(path) }
      inputs.each do |path, digest|
        raise ArgumentError, "Invalid input path" unless path.is_a?(String) && path.bytesize <= 512 && path.match?(%r{\A(?:Gemfile(?:\.lock)?|bin/install-temporal-build-tools|vendor/[a-zA-Z0-9_./-]+)\z}) && path.split("/").none? { |part| [ ".", "..", "" ].include?(part) }
        raise ArgumentError, "Invalid input hash" unless HEX.match?(digest.to_s)
      end
    end

    def key
      Digest::SHA256.hexdigest(JSON.generate(data.sort.to_h.merge("inputs" => data.fetch("inputs").sort.to_h)))
    end

    def verify_checkout!(root)
      raise ArgumentError, "Ruby runtime mismatch" unless RUBY_VERSION == data["ruby_version"] && RbConfig::CONFIG["ruby_version"] == data["ruby_abi"] && Gem::Platform.local.to_s == data["platform"]
      root = File.realpath(root)
      data.fetch("inputs").each do |path, digest|
        target = File.join(root, path)
        raise ArgumentError, "Dependency input mismatch: #{path}" unless File.file?(target) && !File.symlink?(target) && File.realpath(target).start_with?(root + "/") && Digest::SHA256.file(target).hexdigest == digest
      end
      # An added vendored file can change gemspec evaluation too.
      actual = Dir.glob(File.join(root, "vendor/**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) || File.symlink?(path) }.map { |path| path.delete_prefix(root + "/") }
      raise ArgumentError, "Vendored input set changed" unless actual.sort == data.fetch("inputs").keys.grep(%r{\Avendor/}).sort
      true
    end
  end
end
