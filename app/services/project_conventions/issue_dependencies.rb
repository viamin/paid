# frozen_string_literal: true

module ProjectConventions
  module IssueDependencies
    module_function

    def depends_on_line(project:, github_number:, repo: nil, resolved: nil)
      reference = repo.present? ? "#{repo}##{github_number}" : "##{github_number}"
      "#{convention_value(project, resolved:).fetch("depends_on_prefix")} #{reference}"
    end

    def deployment_line(project:, github_number:, repo: nil, resolved: nil)
      reference = repo.present? ? "#{repo}##{github_number}" : "##{github_number}"
      "#{convention_value(project, resolved:).fetch("blocked_by_prefix")} deployment of #{reference}"
    end

    def blocked_by_line(project:, repo:, github_number:, resolved: nil)
      "#{convention_value(project, resolved:).fetch("blocked_by_prefix")} #{repo}##{github_number}"
    end

    def heading(project:, resolved: nil)
      convention_value(project, resolved:).fetch("heading")
    end

    # Appends only missing dependency lines and preserves any content after a
    # mid-body dependency heading.
    def append_dependency_lines(project:, github_numbers: [], dependency_references: [], body:, resolved: nil) # @spec DEPENDENCY-DECLARATIONS-013
      body = remove_superseded_local_lines(
        project:, github_numbers:, dependency_references:, body:, resolved:
      )
      lines = new_dependency_lines(project:, github_numbers:, dependency_references:, body:, resolved:)
      return body if lines.empty?

      dependency_heading = heading(project:, resolved:)
      return insert_under_heading(body:, heading: dependency_heading, lines:) if body.include?(dependency_heading)

      [ body, dependency_heading, lines.join("\n") ].reject(&:blank?).join("\n\n")
    end

    def convention_value(project, resolved: nil)
      resolved || AutomationProfile.for(project:).value("issue_dependency_format")
    end

    def new_dependency_lines(project:, github_numbers:, dependency_references:, body:, resolved:)
      qualified = dependency_references.map do |reference|
        [ reference[0], reference[1]&.downcase, reference.fetch(2, false) ]
      end
      references = github_numbers.map { |number| [ number, nil, false ] } + qualified
      references.uniq.filter_map do |github_number, repo, requires_deployment|
        line = if requires_deployment
          deployment_line(project:, github_number:, repo:, resolved:)
        else
          depends_on_line(project:, github_number:, repo:, resolved:)
        end
        "- #{line}" unless dependency_line_present?(body:, line:, repo:)
      end
    end

    def dependency_line_present?(body:, line:, repo:)
      pattern = Regexp.escape(line)
      pattern.sub!(Regexp.escape(repo), "(?i:#{Regexp.escape(repo)})") if repo
      body.match?(/\b#{pattern}\b/)
    end

    def remove_superseded_local_lines(project:, github_numbers:, dependency_references:, body:, resolved:)
      qualified_numbers = dependency_references.map(&:first).uniq - github_numbers
      local_lines = qualified_numbers.flat_map do |github_number|
        [ depends_on_line(project:, github_number:, resolved:),
          deployment_line(project:, github_number:, resolved:) ]
      end
      local_lines.reduce(body) do |updated_body, line|
        updated_body.gsub(/^[ \t]*- #{Regexp.escape(line)}[ \t]*(?:\r?\n|\z)/, "")
      end
    end

    def insert_under_heading(body:, heading:, lines:)
      heading_start = body.index(heading)
      remainder = body[(heading_start + heading.length)..].to_s
      section, trailing = remainder.split(/(?=\n\s*#)/, 2)
      updated_section = [ section.rstrip, lines.join("\n") ].reject(&:blank?).join("\n")
      [ body[0...heading_start].rstrip, heading, updated_section, trailing.to_s.lstrip ]
        .reject(&:blank?).join("\n\n")
    end
    private_class_method :new_dependency_lines, :dependency_line_present?, :remove_superseded_local_lines,
      :insert_under_heading
  end
end
