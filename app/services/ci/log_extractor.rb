# frozen_string_literal: true

module Ci
  # Reduces CI logs to prompt-sized failure context.
  #
  # Only observed failures belong in a repair prompt. A runner that echoes a
  # shell command definition is showing the workflow's own source, not a
  # failure, so those blocks never reach the reported context.
  # @spec CI-DIAGNOSIS-001
  class LogExtractor
    DEFAULT_MAX_CHARS = 8_000
    SMALL_LOG_CHARS = 10_000
    CONTEXT_BEFORE = 2
    CONTEXT_AFTER = 3
    ERROR_PATTERN = /\b(error|fail(?:ed|ure|ing)?|exception|assert(?:ion)?|fatal|traceback)\b/i
    # A shell command definition and its body. The closing brace must be
    # present, so an unterminated definition is left untouched instead of
    # swallowing the rest of the log.
    COMMAND_DEFINITION_BLOCK = /
      ^[ \t]*\+?[ \t]*
      (?:
        function[ \t]+[A-Za-z_][A-Za-z0-9_.-]*[ \t]*\{
        |
        [A-Za-z_][A-Za-z0-9_.-]*[ \t]*\([ \t]*\)[ \t]*\{
      )
      .*?
      ^[ \t]*\+?[ \t]*\}[ \t]*$
    /mx
    COMMAND_DEFINITION_MARKER = "[shell command definition omitted]"
    RANGE_SEPARATOR = "\n--\n"
    TRUNCATION_MARKER = "... [truncated]"

    def self.call(log_text, max_chars: DEFAULT_MAX_CHARS)
      new(log_text, max_chars: max_chars).extract
    end

    def initialize(log_text, max_chars:)
      @log_text = log_text.to_s
      @max_chars = max_chars
    end

    def extract
      text = observed_log
      return "" if text.blank?
      return truncate(text) if text.length <= SMALL_LOG_CHARS

      evidence_context(text)
    end

    private

    attr_reader :log_text, :max_chars

    def observed_log
      normalized_log.gsub(COMMAND_DEFINITION_BLOCK, COMMAND_DEFINITION_MARKER)
    end

    def normalized_log
      log_text.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
    end

    def evidence_context(text)
      lines = text.lines
      ranges = merge_ranges(evidence_ranges(lines))
      return truncate(text) if ranges.empty?

      selected = select_within_budget(ranges, lines)
      return selected.map { |range| lines[range].join }.join(RANGE_SEPARATOR) if selected.any?

      truncate(lines[ranges.last].join)
    end

    def evidence_ranges(lines)
      matching_line_indexes(lines).map do |index|
        ([ index - CONTEXT_BEFORE, 0 ].max)..([ index + CONTEXT_AFTER, lines.length - 1 ].min)
      end
    end

    def matching_line_indexes(lines)
      lines.each_index.select { |index| lines[index].match?(ERROR_PATTERN) }
    end

    def merge_ranges(ranges)
      ranges.each_with_object([]) do |range, merged|
        if merged.last&.cover?(range.first - 1)
          merged[-1] = merged.last.first..[ merged.last.last, range.last ].max
        else
          merged << range
        end
      end
    end

    # The most recent evidence wins the budget: a runner reports the failure
    # summary at the end of the log, so earlier setup noise must not crowd out
    # the assertion output that identifies the failure.
    def select_within_budget(ranges, lines)
      budget = max_chars
      selected = []

      ranges.reverse_each do |range|
        chunk = lines[range].join
        cost = chunk.length + (selected.empty? ? 0 : RANGE_SEPARATOR.length)
        break if cost > budget

        budget -= cost
        selected.unshift(range)
      end

      selected
    end

    # A CI runner reports its failure summary at the end of the log, so the
    # budget keeps the most recent window and marks what was dropped.
    def truncate(text)
      return text if text.length <= max_chars
      return "" if max_chars <= 0

      "#{text[-max_chars, max_chars]}\n#{TRUNCATION_MARKER}"
    end
  end
end
