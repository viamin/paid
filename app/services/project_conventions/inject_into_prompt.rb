# frozen_string_literal: true

module ProjectConventions
  class InjectIntoPrompt
    SECTION_HEADING = "## Repository Automation Conventions"

    DEPENDENCY_GUIDANCE = <<~TEXT.freeze
      ## Dependency Declaration Format

      Only declarations between `<!-- paid:dependencies:start -->` and
      `<!-- paid:dependencies:end -->` are authoritative in issue/PR bodies
      and trusted comments. Use one block with list items `Implementation of
      #123`, `Acceptance of #123`, or `Deployment of owner/repo#123`. Choose the
      actual milestone required, and put an optional capability scope after an
      em dash. Put related work, discovery history and parent/child links outside
      the block. A merged partial PR or a proposed design does not establish a
      satisfied milestone. Do not clear acceptance or operating guards from the
      wording alone. An empty block explicitly declares no dependencies.
    TEXT

    def self.call(...)
      new(...).call
    end

    attr_reader :prompt, :project

    def initialize(prompt:, project:)
      @prompt = prompt.to_s
      @project = project
    end

    def call
      with_conventions = if prompt.include?(SECTION_HEADING)
        prompt
      else
        "#{prompt.rstrip}\n\n#{build_section}\n"
      end
      return with_conventions if with_conventions.rstrip.end_with?(DEPENDENCY_GUIDANCE.rstrip)

      "#{with_conventions.rstrip}\n\n#{DEPENDENCY_GUIDANCE}"
    end

    private

    def build_section
      profile = AutomationProfile.for(project:)
      lines = [
        SECTION_HEADING,
        "",
        "Treat required items as hard requirements. Treat guidance items as preferred defaults unless the user explicitly overrides them.",
        "",
        commit_line(profile),
        pr_line(profile),
        dependency_line(profile)
      ].compact

      lines.join("\n")
    end

    def commit_line(profile)
      style = profile.value("commit_style")
      strength = profile.required?("commit_style") ? "Required" : "Guidance"

      if style["type"] == "plain"
        fallback = style["fallback_subject"].presence || "Apply agent changes"
        "- Commit subjects: #{strength}. Use plain subjects. Fallback subject: `#{fallback}`."
      else
        allowed_types = profile.allowed_types("commit_style")
        allowed_text = allowed_types.any? ? " Allowed types: `#{allowed_types.join("`, `")}`." : ""
        default_type = style["default_type"].presence || "feat"
        "- Commit subjects: #{strength}. Use conventional commits with default type `#{default_type}`.#{allowed_text}"
      end
    end

    def pr_line(profile)
      style = profile.value("pr_title_style")
      strength = profile.required?("pr_title_style") ? "Required" : "Guidance"
      release_text = profile.significant_for_release? ? " Merged PR titles affect release automation." : ""

      if style["type"] == "plain"
        fallback = style["fallback_subject"].presence || "Agent changes"
        "- PR titles: #{strength}. Use plain titles. Fallback title: `#{fallback}`.#{release_text}"
      else
        allowed_types = profile.allowed_types("pr_title_style")
        allowed_text = allowed_types.any? ? " Allowed types: `#{allowed_types.join("`, `")}`." : ""
        default_type = style["default_type"].presence || "feat"
        "- PR titles: #{strength}. Use conventional commits with default type `#{default_type}`.#{allowed_text}#{release_text}"
      end
    end

    def dependency_line(profile)
      format = profile.value("issue_dependency_format")
      "- Issue and comment dependencies: use bounded declarations. The presentation heading is `#{format["heading"]}`; the Dependency Declaration Format below is required."
    end
  end
end
