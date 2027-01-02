# frozen_string_literal: true

module Issues
  # The only authoritative dependency surface. Headings and surrounding prose
  # are presentation; trusted comment selection remains the caller's job.
  class DependencyBlock
    START_MARKER = "<!-- paid:dependencies:start -->"
    END_MARKER = "<!-- paid:dependencies:end -->"
    MARKER_PATTERN = /\A<!--\s*paid:dependencies\b/i
    REFERENCE = "(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[1-9][0-9]*"
    ACTION = /\A(?<action>Implementation of|Acceptance of|Deployment of|Awaits deployment of|Depends on deployment of|Blocked by deployment of|Depends on:?|Blocked by:?|No longer depends on deployment of|No longer blocked by deployment of|No longer awaits deployment of|No longer depends on|No longer blocked by|Remove deployment dependency(?: on)?|Remove dependency(?: on)?|Unblocked by)\s+/i
    REFERENCES = /\A(?<references>#{REFERENCE}(?:\s*,\s*#{REFERENCE})*)(?:\s*[—–]\s*(?<scope>.+))?\z/
    LIST_ITEM = /\A(?<prefix>[ ]{0,3}(?:[-+*]|[0-9]+[.)])\s+(?:\[[ xX]\]\s+)?)(?<text>.*)\z/
    Entry = Data.define(:reference, :milestone, :remove, :scope)
    Result = Data.define(:present, :entries, :range)

    class Invalid < ArgumentError; end

    def self.call(text, for_append: false) # @spec DEPENDENCY-DECLARATIONS-014
      new(text, for_append:).call
    end

    def initialize(text, for_append: false)
      @text = text.to_s
      @for_append = for_append
      raise Invalid, "Dependency text must be valid UTF-8" unless @text.valid_encoding?
    end

    def call
      content = bounded_content
      return Result.new(present: false, entries: [], range: nil) unless content

      Result.new(present: true, entries: list_items(content).flat_map { |item| parse_item(item) }, range: @block_range)
    end

    private

    def bounded_content
      content = nil
      inside = false
      fence = nil
      offset = 0
      @text.each_line do |line|
        line_start = offset
        offset += line.length
        stripped = line.strip
        if fence
          closing = /\A[ ]{0,3}#{Regexp.escape(fence[0])}{#{fence.length},}[ \t]*(?:\r?\n)?\z/
          fence = nil if closing.match?(line)
          next
        end
        if (match = line.match(/\A[ ]{0,3}(`{3,}|~{3,})/))
          raise Invalid, "Code fences are not dependency declarations" if inside
          fence = match[1]
          next
        end
        next if line.start_with?("    ", "\t") && !inside
        if line.start_with?("    ", "\t") && [ START_MARKER, END_MARKER ].include?(stripped)
          raise Invalid, "Dependency markers cannot be indented code"
        end

        case stripped
        when START_MARKER
          raise Invalid, "Use exactly one dependency block per body or comment" if inside || content
          inside = true
          content = []
          @block_start = line_start
        when END_MARKER
          raise Invalid, "Dependency end marker has no start marker" unless inside
          inside = false
          @block_range = @block_start...offset
        else
          if stripped.match?(MARKER_PATTERN)
            raise Invalid, "Invalid dependency block marker"
          end
          content << line if inside
        end
      end
      raise Invalid, "Dependency block has no end marker" if inside
      if @for_append && fence && content.nil?
        raise Invalid, "Close the Markdown code fence before adding dependency declarations"
      end

      content
    end

    def list_items(content)
      items = []
      indentation = nil
      content.each do |line|
        next if line.strip.empty?

        if (match = LIST_ITEM.match(line.chomp))
          items << match[:text].strip
          indentation = match[:prefix].each_char.reduce(0) { |column, char| char == "\t" ? column + (4 - column % 4) : column + 1 }
        elsif indentation && line[/\A[ \t]*/].each_char.reduce(0) { |column, char| char == "\t" ? column + (4 - column % 4) : column + 1 } >= indentation
          items[-1] += " #{line.strip}"
        else
          raise Invalid, "Dependencies must be explicit list-item declarations"
        end
      end
      items
    end

    def parse_item(item)
      action = ACTION.match(item)
      wording = action&.[](:action).to_s.downcase.delete_suffix(":")
      refs = REFERENCES.match(action ? item[action.end(0)..] : item)
      raise Invalid, "Unsupported dependency declaration: use Implementation of, Acceptance of, or Deployment of" unless refs

      milestone = if wording.include?("deployment")
        "deployment"
      elsif wording == "implementation of"
        "implementation"
      else
        "acceptance"
      end
      remove = wording.start_with?("no longer", "remove", "unblocked")
      refs[:references].split(/\s*,\s*/).map do |reference|
        identity = if reference.start_with?("#")
          reference.delete_prefix("#").to_i
        else
          owner_repo, number = reference.split("#", 2)
          [ *owner_repo.downcase.split("/", 2), number.to_i ]
        end
        Entry.new(reference: identity, milestone:, remove:, scope: refs[:scope])
      end
    end
  end
end
