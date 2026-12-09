# frozen_string_literal: true

module WorkerSettings
  # @spec RAILS-CONTROL-PLANE-046
  class GoodJobQueues
    TARGETS = {
      "within_5_seconds" => 5,
      "within_30_seconds" => 30,
      "within_5_minutes" => 300,
      "within_1_hour" => 3600,
      "shadow_evaluation" => 3600
    }.freeze
    DEFAULT_ALLOCATION = "within_5_seconds:1;within_30_seconds:2;within_5_minutes:2;within_1_hour:1;shadow_evaluation:1"
    LEGACY = {
      "default" => "within_30_seconds",
      "maintenance" => "within_5_minutes",
      "metrics" => "within_30_seconds",
      "knowledge" => "within_5_minutes",
      "low_priority" => "within_1_hour"
    }.freeze

    class << self
      def normalize(value)
        queues = parse(value)
        return value unless queues

        serialize(normalized(queues))
      end

      def reconcile(value, max_threads:)
        queues = parse(value)
        raise ArgumentError, "Invalid GoodJob queue allocation" unless queues

        queues = normalized(queues)
        minimum = queues.size
        raise ArgumentError, "GoodJob requires at least #{minimum} threads for its isolated pools" if max_threads.to_i < minimum

        surplus = queues.values.sum - max_threads.to_i
        (TARGETS.keys.reverse + (queues.keys - TARGETS.keys)).each do |name|
          break unless surplus.positive?
          next unless queues.key?(name)

          reclaimed = [ queues[name] - 1, surplus ].min
          queues[name] -= reclaimed
          surplus -= reclaimed
        end
        serialize(queues)
      end

      def parse(value)
        entries = value.to_s.split(";", -1).map(&:strip)
        return if entries.empty? || entries.any?(&:empty?)

        entries.each_with_object({}) do |entry, queues|
          match = /\A([a-z][a-z0-9_]*):(\d+)\z/.match(entry)
          return unless match
          return if queues.key?(match[1])

          queues[match[1]] = match[2].to_i
        end
      end

      # @spec RAILS-CONTROL-PLANE-050
      def with_legacy_aliases(value)
        parse(value).map do |name, threads|
          aliases = LEGACY.select { |_legacy, target| target == name }.keys
          "#{([ name ] + aliases).join(',')}:#{threads}"
        end.join(";")
      end

      private

      def normalized(queues)
        result = queues.each_with_object({}) do |(name, threads), values|
          target = LEGACY.fetch(name, name)
          values[target] = values.fetch(target, 0) + threads
        end
        # Legacy default mixed chat and dispatch; move one spare slot to chat.
        if queues.fetch("default", 0) > 1 && !queues.key?("within_5_seconds")
          result["within_30_seconds"] -= 1
          result["within_5_seconds"] = 1
        end
        result.transform_values! { |threads| [ threads, 1 ].max }
        TARGETS.each_key { |name| result[name] = [ result.fetch(name, 0), 1 ].max }
        result
      end

      def serialize(queues)
        queues.map { |name, threads| "#{name}:#{threads}" }.join(";")
      end
    end
  end
end
