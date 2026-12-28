# frozen_string_literal: true

module ProjectConventions
  module IssueDependencies
    module_function

    def depends_on_line(project:, github_number:, repo: nil, resolved: nil, milestone: "acceptance")
      raise ArgumentError, "Unsupported dependency milestone" unless %w[implementation acceptance].include?(milestone)

      "#{milestone.capitalize} of #{reference(github_number:, repo:)}"
    end

    def deployment_line(project:, github_number:, repo: nil, resolved: nil)
      "Deployment of #{reference(github_number:, repo:)}"
    end

    def blocked_by_line(project:, repo:, github_number:, resolved: nil)
      depends_on_line(project:, repo:, github_number:, resolved:)
    end

    def task_dependency_line(project:, task:, index:, github_number:, resolved: nil)
      selected = task_milestones(task:).fetch(index.to_s, "acceptance")
      depends_on_line(project:, github_number:, milestone: selected, resolved:)
    end

    def task_milestones(task:)
      milestones = task[:dependency_milestones] || task["dependency_milestones"] || {}
      raise ArgumentError, "dependency_milestones must be an object" unless milestones.is_a?(Hash)

      indices = Array(task[:dependencies] || task["dependencies"]).map(&:to_s)
      milestones.transform_keys(&:to_s).transform_values(&:to_s).sort.to_h.tap do |normalized|
        unless normalized.keys.all? { |index| indices.include?(index) } && normalized.values.all? { |value| %w[implementation acceptance].include?(value) }
          raise ArgumentError, "Unsupported dependency milestone or undeclared task index"
        end
      end
    end

    def heading(project:, resolved: nil)
      convention_value(project, resolved:).fetch("heading")
    end

    def convention_value(project, resolved: nil)
      resolved || AutomationProfile.for(project:).value("issue_dependency_format")
    end

    def block(lines:)
      ([ Issues::DependencyBlock::START_MARKER ] + lines.map { |line| line.start_with?("- ") ? line : "- #{line}" } +
        [ Issues::DependencyBlock::END_MARKER ]).join("\n")
    end

    # Only the validated block is authoritative. A reference in surrounding
    # prose must neither suppress a declaration nor create one.
    def append_dependency_lines(project:, github_numbers: [], dependency_references: [], body:, resolved: nil) # @spec DEPENDENCY-DECLARATIONS-013, DEPENDENCY-DECLARATIONS-016
      lines = github_numbers.map { |number| depends_on_line(project:, github_number: number, resolved:) }
      lines += dependency_references.map do |number, repo, deployment|
        if deployment
          deployment_line(project:, github_number: number, repo:, resolved:)
        else
          depends_on_line(project:, github_number: number, repo:, resolved:)
        end
      end
      append_lines(project:, lines:, body:, resolved:)
    end

    def append_lines(project:, lines:, body:, resolved: nil)
      existing = Issues::DependencyBlock.call(body, for_append: lines.any?)
      return body if lines.empty?

      requirements = Issues::ParseDependencies.extract_requirements(body:)
      additions = Issues::DependencyBlock.call(block(lines:)).entries
      additions.each do |entry|
        kind = entry.reference.is_a?(Array) ? :cross : :local
        identity = entry.reference
        if kind == :local && project.respond_to?(:issue_target_repository)
          qualified = requirements[:cross].keys.find do |owner, repo, number|
            number == identity && "#{owner}/#{repo}".casecmp?(project.issue_target_repository)
          end
          kind, identity = :cross, qualified if qualified
        end
        current = requirements[kind][identity]
        next if current && entry.milestone != "deployment"

        requirements[kind][identity] = { milestone: entry.milestone, scope: entry.scope || current&.[](:scope) }
      end
      replacement = block(lines: requirement_lines(requirements))
      if existing.present
        original = body[existing.range]
        replacement += "\n" if original.end_with?("\n")
        return body if original == replacement

        body[0...existing.range.begin] + replacement + body[existing.range.end..]
      else
        [ body.to_s.rstrip, heading(project:, resolved:), replacement ].reject(&:blank?).join("\n\n")
      end
    end

    def requirement_lines(requirements)
      requirements.flat_map do |kind, entries|
        entries.map do |identity, requirement|
          target = kind == :local ? "##{identity}" : "#{identity[0]}/#{identity[1]}##{identity[2]}"
          scope = requirement[:scope].present? ? " — #{requirement[:scope]}" : ""
          "#{requirement.fetch(:milestone).capitalize} of #{target}#{scope}"
        end
      end
    end

    def remove_dependency(body:, references:, comment: false) # @spec DEPENDENCY-DECLARATIONS-016
      existing = Issues::DependencyBlock.call(body)
      return [ nil, "missing" ] unless existing.present

      identities = references.flat_map do |reference|
        Issues::DependencyBlock.call(block(lines: [ "Acceptance of #{reference}" ])).entries.map(&:reference)
      end
      matches = existing.entries.select { |entry| !entry.remove && identities.include?(entry.reference) }
      return [ nil, "missing" ] if matches.empty?
      return [ nil, "ambiguous" ] unless matches.one?

      selected = matches.first
      entries = existing.entries.reject { |entry| entry.equal?(selected) }
      entries << selected.with(remove: true) if comment
      lines = entries.map do |entry|
        target = entry.reference.is_a?(Array) ? "#{entry.reference[0]}/#{entry.reference[1]}##{entry.reference[2]}" : "##{entry.reference}"
        action = entry.remove ? "Remove dependency" : "#{entry.milestone.capitalize} of"
        scope = entry.scope.present? ? " — #{entry.scope}" : ""
        "#{action} #{target}#{scope}"
      end
      replacement = block(lines:)
      replacement += "\n" if body[existing.range].end_with?("\n")
      [ body[0...existing.range.begin] + replacement + body[existing.range.end..], nil ]
    end

    def reference(github_number:, repo:)
      repo.present? ? "#{repo}##{github_number}" : "##{github_number}"
    end
    private_class_method :requirement_lines, :reference
  end
end
