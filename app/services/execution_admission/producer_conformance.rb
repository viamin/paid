# frozen_string_literal: true

module ExecutionAdmission
  # The conformance receipt is the operator- and pipeline-visible surface of
  # the producer inventory: it names every family, reports tracked source
  # paths that vanished, reports container-creating paths that no family
  # registers, and states whether strict activation may be considered. It
  # reads the working tree only; it changes no flag, capacity, worker or
  # reservation.
  # @spec EXECUTION-ADMISSION-010
  class ProducerConformance
    PRODUCER_PATTERN = /\bcreate_container\b|\bstart_container\b|Docker::Container\.create|\bdocker\s+(run|build)\b/
    SCANNED_ROOTS = %w[app lib bin scripts].freeze

    def self.call(inventory: ProducerInventory.current)
      new(inventory:).call
    end

    def initialize(inventory:, root: Rails.root)
      @inventory = inventory
      @root = Pathname.new(root)
    end

    def call
      {
        verdict: verdict,
        strict_activation_available: @inventory.strict_activation_available?,
        source_drift: source_drift,
        unregistered_producers: unregistered_producers,
        families: families,
        generated_at: Time.current
      }
    end

    private

    attr_reader :root

    def verdict
      return :source_drift if source_drift.any?
      return :unregistered_producer if unregistered_producers.any?

      :conforming
    end

    def source_drift
      @source_drift ||= @inventory.source_drift
    end

    def unregistered_producers
      @unregistered_producers ||= begin
        registered = @inventory.registered_paths
        scanned_producers.reject { |path| registered.include?(path) }
      end
    end

    def families
      @inventory.entries.map do |entry|
        {
          key: entry.key, owner: entry.owner, paths: entry.paths,
          implementation: entry.implementation,
          source_verification: entry.source_verification,
          operating_verification: entry.operating_verification,
          availability: entry.availability
        }
      end
    end

    def scanned_producers
      scanned_files.select { |path| producer_path?(path) }.sort
    end

    def scanned_files
      SCANNED_ROOTS.flat_map do |directory|
        Dir.glob(root.join(directory, "**", "*.{rb,sh}")).map { |path| path.delete_prefix("#{root}/") }
      end.reject { |path| scanner_file?(path) }
    end

    # This scanner names the patterns it detects, so it excludes its own source.
    def scanner_file?(path)
      root.join(path).expand_path == scanner_file
    end

    def scanner_file
      @scanner_file ||= Pathname.new(__FILE__).expand_path
    end

    def producer_path?(path)
      File.read(root.join(path), encoding: "bom|utf-8").scrub.lines.any? { |line| producer_line?(line) }
    end

    def producer_line?(line)
      code = line.strip
      return false if code.start_with?("#")

      code.match?(PRODUCER_PATTERN)
    end
  end
end
