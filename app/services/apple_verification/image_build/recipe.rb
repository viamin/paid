# frozen_string_literal: true

require "digest"
require "yaml"

module AppleVerification
  module ImageBuild
    # Validated view over the committed build recipe (apple/worker/recipe.yaml).
    # The recipe is the single source of truth for the worker image: it pins
    # every build input, and a published image must record facts that match it.
    # @spec APPLE-IMAGE-001
    # @spec APPLE-IMAGE-002
    # @spec APPLE-IMAGE-004
    class Recipe
      DEFAULT_PATH = "apple/worker/recipe.yaml"

      InvalidRecipeError = Class.new(ArgumentError)

      attr_reader :path, :attributes

      def self.call(path: nil)
        new(path: path).call
      end

      def initialize(path: nil)
        @path = File.expand_path(path || Rails.root.join(DEFAULT_PATH))
      end

      def call
        @validator = Validator.new(load_attributes)
        @validator.validate!
        @attributes = @validator.attributes
        self
      end

      # Digest of the committed recipe bytes. A published image records it so
      # the image can be traced back to the exact inputs that produced it.
      def sha256
        Digest::SHA256.file(path).hexdigest
      end

      # Operator-recorded inputs that are still missing. The build refuses to
      # run while any gap remains; the recipe itself stays valid.
      def gaps
        @validator.gaps
      end

      def complete?
        gaps.empty?
      end

      def [](key)
        attributes[key.to_s]
      end

      def source
        self["source"]
      end

      def builder
        self["builder"]
      end

      def disk
        self["disk"]
      end

      def toolchain
        self["toolchain"]
      end

      def variant
        self["variant"]
      end

      def capabilities
        self["capabilities"]
      end

      def resources
        self["resources"]
      end

      def guest_account
        self["guest_account"]
      end

      def network
        self["network"]
      end

      def registry
        self["registry"]
      end

      def capacity
        self["capacity"]
      end

      def sanitizer
        self["sanitizer"]
      end

      def name
        self["name"]
      end

      def xcode
        toolchain.fetch("xcode")
      end

      def xcodegen
        toolchain.fetch("xcodegen")
      end

      def guest_executor
        toolchain.fetch("guest_executor")
      end

      def required_capabilities
        guest_executor.fetch("required_capabilities")
      end

      private

      def load_attributes
        parsed = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
        raise InvalidRecipeError, "build recipe must be a mapping" unless parsed.is_a?(Hash)

        parsed.deep_stringify_keys
      rescue Psych::SyntaxError => error
        raise InvalidRecipeError, "build recipe is not valid YAML: #{error.message}"
      rescue Errno::ENOENT, Errno::EACCES => error
        raise InvalidRecipeError, "build recipe could not be read: #{error.message}"
      end
    end
  end
end
