# frozen_string_literal: true

# Explicitly migrates historical dependency fixtures to the current wire
# format. Raw/unbounded-input regressions deliberately do not use this helper.
module DependencyDeclarationFixtures
  def bounded_dependency_fixture(text, empty: false)
    return text unless text.is_a?(String)
    return text if Issues::DependencyBlock.call(text).present

    local, cross = Issues::ParseDependencies.extract_legacy(body: text)
    removed_local = Set.new
    removed_cross = Set.new
    parser = Issues::ParseDependencies.new(issue: nil, body: text, legacy: true)
    parser.send(:extract_removal_refs, text, removed_local, removed_cross)
    references = '(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[1-9][0-9]*'
    simple = /\A(?:#{references})(?:\s*,\s*(?:#{references}))*\.?\z/
    lines = []
    context = []
    dependency_section = false
    text.each_line do |line|
      content = line.strip
      if content.start_with?("# ", "## ", "### ")
        dependency_section = content.match?(/dependenc|blockers|prerequisites/i)
        context << line
        next
      end
      candidate = content.sub(/\A(?:[-+*]|[0-9]+[.)])\s+(?:\[[ xX]\]\s+)?/, "")
      if (match = candidate.match(/\A(?:depends? on:?|blocked? by:?|requires?)\s+(.+)\z/i)) && simple.match?(match[1])
        lines << "Acceptance of #{match[1].delete_suffix(".")}"
      elsif (match = candidate.match(/\A(?:awaits deployment of|depends on deployment of|blocked by deployment of)\s+(.+)\z/i)) && simple.match?(match[1])
        lines << "Deployment of #{match[1].delete_suffix(".")}"
      elsif dependency_section && simple.match?(candidate)
        lines << "Acceptance of #{candidate.delete_suffix(".")}"
      else
        context << line
      end
    end
    if !empty && lines.empty? && local.empty? && cross.empty? && removed_local.empty? && removed_cross.empty?
      return text
    end
    if lines.empty?
      lines = local.map { |number, deployment| "#{deployment ? "Deployment" : "Acceptance"} of ##{number}" }
      lines += cross.map { |(owner, repo, number), deployment| "#{deployment ? "Deployment" : "Acceptance"} of #{owner}/#{repo}##{number}" }
    end
    lines += removed_local.map { |number| "Remove dependency ##{number}" }
    lines += removed_cross.map { |owner, repo, number| "Remove dependency #{owner}/#{repo}##{number}" }
    [ context.join.rstrip, ProjectConventions::IssueDependencies.block(lines:) ].reject(&:empty?).join("\n\n")
  end
end

RSpec.configure do |config|
  config.include DependencyDeclarationFixtures
end
