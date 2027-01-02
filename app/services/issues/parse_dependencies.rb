# frozen_string_literal: true

module Issues
  # Persists declarations from explicit paid:dependencies HTML-comment bounds.
  # All readiness and merge consumers share this extractor. The legacy grammar
  # below is reachable only through explicit migration preview/reconciliation;
  # ordinary synchronization never scans unbounded prose or old comments.
  class ParseDependencies
    PENDING_SYNC = "Waiting for dependency sync"
    MISSING_TARGET_PREFIX = "Waiting for local prerequisite sync: "

    def self.pending_sync?(diagnostic)
      diagnostic == PENDING_SYNC || diagnostic.to_s.start_with?(MISSING_TARGET_PREFIX)
    end

    INLINE_DEPENDS_PATTERN = /
      \b(?:depends?\s+on|blocked?\s+by)\b   # Keyword
      :?\s*                                 # Optional colon
      ((?:(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#\d+[\s,]*)+)  # One or more refs
    /xi

    # Matches deployment-blocking phrasing: "awaits deployment of #N",
    # "depends on deployment of #N", "blocked by deployment of #N".
    INLINE_DEPLOYMENT_PATTERN = /
      \b(?:
        awaits\s+deployment\s+of
        |(?:depends?\s+on|blocked?\s+by)\s+deployment\s+of
      )\b
      :?\s*
      ((?:(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#\d+[\s,]*)+)
    /xi

    # Inside a "## Dependencies" section, users commonly write list items as
    # bare phrases like "- Deployment of #101" without a preceding verb.
    SECTION_DEPLOYMENT_PATTERN = /
      \bdeployment\s+of\b
      :?\s*
      ((?:(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#\d+[\s,]*)+)
    /xi

    # `Blocks #N` identifies work gated by the current issue, so it cannot
    # serve as a prerequisite declaration for the current issue.
    REVERSE_DIRECTION_BLOCKS_PATTERN = /\bblocks?\s+(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#[1-9]\d*/i

    INLINE_REMOVAL_PATTERN = /
      \b(?:
        no\s+longer\s+(?:                              # "no longer ..."
          awaits\s+deployment\s+of                     # "no longer awaits deployment of"
          |(?:depends?\s+on|blocked?\s+by)(?:\s+deployment\s+of)?  # "no longer depends on [deployment of]"
        )\b
        |unblocked\s+by\b                              # "unblocked by"
        |remove\s+(?:deployment\s+)?dependenc(?:y|ies)\b(?:\s+on\b)?  # "remove [deployment] dependency [on]"
      )
      :?\s*                                            # Optional colon
      ((?:(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#\d+[\s,]*)+) # local or cross-repo refs
    /xi

    # Matches phrases that mention issue refs but must NOT be treated as
    # dependencies. Applied in both section-path (before bare-ref extraction)
    # and inline-path (before INLINE_DEPENDS_PATTERN) so that e.g.
    # "Not blocked by #N" is not misread as "blocked by #N". Also strips
    # deployment-worded variants like "Not blocked by deployment of #N".
    NON_DEPENDENCY_PATTERN = /
      \b(?:independent\s+of|not\s+blocked\s+by|no\s+dependency\s+on)
      (?:\s+deployment\s+of)?\b
      :?\s*
      ((?:(?:[a-zA-Z0-9._-]+\/[a-zA-Z0-9._-]+)?\#\d+[\s,]*)+)
    /xi

    # Matches cross-repo references like owner/repo#123
    # Uses [1-9]\d* to reject #0 — GitHub issues start at 1 and the DB
    # CHECK constraint requires depends_on_number > 0.
    CROSS_REPO_REF_PATTERN = /([a-zA-Z0-9._-]+)\/([a-zA-Z0-9._-]+)\#([1-9]\d*)/

    # Matches same-project references like #123
    ISSUE_REF_PATTERN = /\#(\d+)/

    DEPENDENCY_HEADING_PATTERN = /\bdependenc(?:y|ies)\b/i
    CHILD_LISTING_HEADING_PATTERN = /\b(?:child\s+issues?|sub[- ]?issues?|sub[- ]?tasks?)\b/i
    DIRECTIVE_KEYWORD_PATTERN = /\b(?:depends?\s+on|blocked?\s+by|awaits\s+deployment\s+of|remove\s+(?:deployment\s+)?dependenc(?:y|ies))\b/i
    # A comma can attribute the directive only when it immediately follows the
    # numbered subject (for example, "#4707, blocked by owner/repo#557").
    # This deliberately does not match an unrelated reference elsewhere in the
    # clause before a current item's directive.
    DIRECTIVE_SUBJECT_SEPARATOR_PATTERN = /(?:\s*:\s*|,\s*|\s+)/
    CLAUSE_SUBJECT_PATTERN = /
      (?:\b(?:issue|pr|pull request)\s+)?#(\d+)#{DIRECTIVE_SUBJECT_SEPARATOR_PATTERN}
      (?:(?:is|was|are|were|has(?:\s+been)?|have\s+been|had\s+been|explicitly|currently|also|now|no longer)\s+)*
      (?=depends?\s+on|blocked?\s+by|awaits\s+deployment\s+of)
    /ix
    DIRECTIVE_SUBJECT_PATTERN = /(?:\b(?:issue|pr|pull request)\s+)?#(\d+)#{DIRECTIVE_SUBJECT_SEPARATOR_PATTERN}(?:(?:is|was|are|were|has(?:\s+been)?|have\s+been|had\s+been|explicitly|currently|also|now|no longer)\s+)*\z/i
    MARKDOWN_HEADING_PATTERN = /^[ \t]{0,3}\#{1,6}[ \t]+(.+?)\s*#*\s*$/
    FENCED_CODE_BLOCK_PATTERN = /^[ \t]{0,3}(`{3,}|~{3,})/
    CLOSING_FENCE_PATTERN = /\A[ \t]{0,3}(`{3,}|~{3,})[ \t]*(?:\r?\n)?\z/
    # CommonMark permits up to three leading spaces before a list marker; four
    # spaces begin an indented code block instead.
    LIST_ITEM_PATTERN = /^([ ]{0,3}(?:[-+*]|\d+[.)])[ \t]+(?:\[[ xX]\][ \t]+)?)(.+)$/
    # Indented non-blank content: a continuation of the preceding list item.
    CONTINUATION_LINE_PATTERN = /^[ \t]+\S/

    attr_reader :issue, :adjacency, :comments, :body, :reconcile

    def initialize(issue:, adjacency: nil, comments: [], body: nil, reconcile: true, current_issue_number: nil, dependency_heading: nil, legacy: false)
      @issue = issue
      @dependency_heading = dependency_heading
      @current_issue_number = current_issue_number || (issue.github_number if issue.respond_to?(:github_number))
      @adjacency = adjacency
      @comments = comments || []
      @body = body || issue&.body
      @source_body = issue&.body
      @source_updated_at = issue.github_updated_at if issue.respond_to?(:github_updated_at)
      @reconcile = reconcile
      @legacy = legacy
    end

    def self.call(...)
      new(...).call
    end

    def self.extract(body:, comments: [], current_issue_number: nil, dependency_heading: nil)
      new(issue: nil, body: body, comments: comments, current_issue_number: current_issue_number, dependency_heading:).extract
    end

    # Explicit migration preview only. Normal synchronization and admission
    # never fall back to scanning arbitrary prose.
    def self.extract_legacy(body:, comments: [], current_issue_number: nil, dependency_heading: nil)
      new(issue: nil, body:, comments:, current_issue_number:, dependency_heading:, legacy: true).extract
    end

    def self.extract_requirements(body:, comments: [], current_issue_number: nil, dependency_heading: nil)
      parser = new(issue: nil, body:, comments:, current_issue_number:, dependency_heading:)
      parser.extract
      parser.requirements
    end

    attr_reader :requirements

    def extract
      local_deps, cross_deps = resolve_dependencies

      [ local_deps, cross_deps ]
    end

    def call
      raise ArgumentError, "issue is required" if issue.nil?

      issue.with_lock do
        # A newer import may have committed while the comments were in flight.
        next false unless issue.body == @source_body && issue.github_updated_at == @source_updated_at

        @missing_numbers = []
        changed = synchronize_dependencies
        record_declaration_error(missing_target_error) unless @legacy
        changed
      end
    rescue DependencyBlock::Invalid => error
      record_declaration_error(error.message.truncate(500)) unless @legacy
      raise
    end

    private

    attr_reader :declared_local_references, :declared_cross_references

    def missing_target_error
      return if @missing_numbers.blank?

      numbers = @missing_numbers.map { |number| "##{number}" }.join(", ")
      "#{MISSING_TARGET_PREFIX}#{numbers}".truncate(500)
    end

    # Errors are a technical gate, independent of labels and human holds.
    # A stale parser may not change the status of a newer source revision.
    def record_declaration_error(message) # @spec DEPENDENCY-DECLARATIONS-014
      return if message.nil? && issue.dependency_declaration_error.nil?

      changed = Issue.where(id: issue.id, body: @source_body, github_updated_at: @source_updated_at)
        .where("dependency_declaration_error IS DISTINCT FROM ?", message)
        .update_all(dependency_declaration_error: message, updated_at: Time.current)
      return unless changed.positive?

      issue.reload
      Dashboard::CacheVersion.bump(issue.project.account, scope: Dashboard::CacheVersion::LISTS_SCOPE)
    end

    def synchronize_dependencies
      local_deps, cross_deps, provenance = resolve_dependencies

      current_deps = issue.issue_dependencies.includes(depends_on_issue: :project).to_a
      if !@legacy && !@bounded_body_present && current_deps.any? && current_deps.any? { |dependency| undeclared_prerequisite?(dependency) }
        raise DependencyBlock::Invalid, "Backfill a bounded dependency section before replacing existing prerequisites"
      end
      current_local_by_id = current_deps.select(&:local?).index_by(&:depends_on_issue_id)
      current_external_by_key = current_deps.select(&:external?).index_by do |d|
        [ d.depends_on_owner.downcase, d.depends_on_repo.downcase, d.depends_on_number ]
      end

      return false if local_deps.empty? && cross_deps.empty? &&
               current_local_by_id.empty? && current_external_by_key.empty?

      before = dependency_signature(current_deps)
      new_local_deps = sync_local_deps(local_deps, current_local_by_id, provenance[:local])
      current_state = { local_by_id: current_local_by_id, external_by_key: current_external_by_key }
      new_cross_refs = sync_cross_project_deps(
        cross_deps, local_deps, current_state, new_local_deps, provenance
      )

      kept_local_ids = new_local_deps.keys.to_set | new_cross_refs[:resolved_ids]
      remove_stale_local_deps(current_local_by_id.keys.to_set, kept_local_ids)
      remove_stale_external_deps(current_external_by_key.keys.to_set, new_cross_refs[:external_keys])
      changed = before != dependency_signature(issue.issue_dependencies.reload)
      reconcile_dependency_cycles if changed && reconcile
      changed
    end

    # A bounded comment block is a declaration surface, so an effective bounded
    # comment declaration already covers the prerequisites it names. Only a
    # prerequisite that no bounded declaration names still needs a body
    # backfill before synchronization may replace it.
    def undeclared_prerequisite?(dependency)
      return !declared_cross_references.include?(external_reference(dependency)) if dependency.external?

      target = dependency.depends_on_issue
      return true if target.nil?

      !declared_target?(target)
    end

    # A local reference names a target in the source issue repository; a
    # qualified reference names a target in the named repository.
    def declared_target?(target)
      repository = issue_repository_key(target.project)
      return true if declared_cross_references.include?([ *repository, target.github_number ])
      return true if declared_local_references.include?(target.github_number) && repository == issue_repository_key(issue.project)

      false
    end

    def external_reference(dependency)
      [ dependency.depends_on_owner.downcase, dependency.depends_on_repo.downcase, dependency.depends_on_number ]
    end

    # Reconciliation reads the same persisted effective graph as admission.
    # It never edits a declaration: repair remains an explicit GitHub action.
    # A newly detected cycle is offered to the policy-gated automatic start.
    def reconcile_dependency_cycles
      cycles = Issues::DependencyCycles.call(account: issue.project.account)
      CycleAnalyses::AutoStart.call(cycles:)
      Dashboard::CacheVersion.bump(issue.project.account, scope: Dashboard::CacheVersion::LISTS_SCOPE)
    end

    def dependency_signature(dependencies)
      dependencies.map do |dependency|
        [ dependency.id, dependency.depends_on_issue_id, dependency.depends_on_owner,
          dependency.depends_on_repo, dependency.depends_on_number, dependency.requires_deployment,
          dependency.declaration_source, dependency.declaration_url ]
      end.sort_by(&:first)
    end

    # Processes body then comments in the order given. Within a single comment,
    # removals take precedence over additions. Across comments, a later
    # directive can override an earlier one (e.g., re-add after removal).
    # Callers must supply comments sorted oldest-first for correct semantics.
    #
    # Returns two hashes keyed by ref identifier with boolean values indicating
    # whether the resulting dependency requires deployment:
    #   local_deps:  { github_number => requires_deployment? }
    #   cross_deps:  { [owner, repo, number] => requires_deployment? }
    def resolve_dependencies
      return resolve_legacy_dependencies if @legacy

      resolve_bounded_dependencies
    end

    def resolve_bounded_dependencies # @spec DEPENDENCY-DECLARATIONS-014, DEPENDENCY-DECLARATIONS-015
      local_deps = {}
      cross_deps = {}
      @requirements = { local: {}, cross: {} }
      provenance = { local: {}, cross: {} }
      @declared_local_references = Set.new
      @declared_cross_references = Set.new
      surfaces = [ [ body, "issue_body", issue_url ] ] + comments.map do |comment|
        [ comment_body(comment), "issue_comment", comment_url(comment) ]
      end
      surfaces.each_with_index do |(text, source, url), index|
        block = DependencyBlock.call(text)
        @bounded_body_present = block.present if index.zero?
        next unless block.present

        if block.entries.empty?
          local_deps.clear
          cross_deps.clear
          @requirements.each_value(&:clear)
          provenance.each_value(&:clear)
        end
        block.entries.each { |entry| declare_reference(entry) }
        additions, removals = block.entries.partition { |entry| !entry.remove }
        additions.each do |entry|
          kind = entry.reference.is_a?(Array) ? :cross : :local
          deps = kind == :cross ? cross_deps : local_deps
          old = @requirements[kind][entry.reference]
          deployment = entry.milestone == "deployment" || deps[entry.reference] == true
          deps[entry.reference] = deployment
          @requirements[kind][entry.reference] = {
            milestone: deployment ? "deployment" : ((old&.[](:milestone) == "acceptance") ? "acceptance" : entry.milestone),
            scope: entry.scope || old&.[](:scope)
          }
          provenance[kind][entry.reference] = { source:, url: }
        end
        removals.each do |entry|
          kind = entry.reference.is_a?(Array) ? :cross : :local
          (kind == :cross ? cross_deps : local_deps).delete(entry.reference)
          @requirements[kind].delete(entry.reference)
          provenance[kind].delete(entry.reference)
        end
      end
      [ local_deps, cross_deps, provenance ]
    end

    # Every reference named by a bounded block is an explicit declaration,
    # including removals: the author acknowledged that prerequisite.
    def declare_reference(entry)
      if entry.reference.is_a?(Array)
        declared_cross_references << entry.reference
      else
        declared_local_references << entry.reference
      end
    end

    def resolve_legacy_dependencies
      local_deps = {}
      cross_deps = {}
      provenance = { local: {}, cross: {} }

      if body.present?
        extract_body_refs(body, local_deps, cross_deps)
        record_provenance(provenance, local_deps, cross_deps, "issue_body", issue_url)
      end

      comments.each do |comment|
        comment_body = comment_body(comment)
        next if comment_body.blank?

        added_local = {}
        added_cross = {}
        extract_body_refs(comment_body, added_local, added_cross)

        removed_local = Set.new
        removed_cross = Set.new
        extract_removal_refs(comment_body, removed_local, removed_cross)

        # Within a single comment, removals win over additions.
        removed_local.each { |num| added_local.delete(num) }
        removed_cross.each { |key| added_cross.delete(key) }

        merge_refs(local_deps, added_local)
        merge_refs(cross_deps, added_cross)
        record_provenance(provenance, added_local, added_cross, "issue_comment", comment_url(comment))
        removed_local.each { |num| local_deps.delete(num) }
        removed_cross.each { |key| cross_deps.delete(key) }
        removed_local.each { |num| provenance[:local].delete(num) }
        removed_cross.each { |key| provenance[:cross].delete(key) }
      end

      [ local_deps, cross_deps, provenance ]
    end

    def record_provenance(provenance, local_deps, cross_deps, source, url)
      local_deps.each_key { |key| provenance[:local][key] = { source:, url: } }
      cross_deps.each_key { |key| provenance[:cross][key] = { source:, url: } }
    end

    def comment_body(comment)
      comment.respond_to?(:body) ? comment.body.to_s : comment.to_s
    end

    def comment_url(comment)
      comment.html_url if comment.respond_to?(:html_url)
    end

    def issue_url
      issue.github_url if issue.respond_to?(:github_url)
    end

    # Merges new ref additions into the running map. A deployment flag, once
    # set by any directive, sticks until the ref is removed — so upgrading a
    # plain "Depends on #N" to "Awaits deployment of #N" later in the text
    # promotes the dep, but a later "Depends on #N" cannot silently downgrade
    # a deployment dep. Explicit removal + re-add resets the flag.
    def merge_refs(dest, src)
      src.each do |key, requires_deployment|
        dest[key] = true if requires_deployment
        dest[key] = false unless dest.key?(key)
      end
    end

    # Extracts both local (#N) and cross-repo (owner/repo#N) removal refs.
    # INLINE_REMOVAL_PATTERN has a single capture group, so scan yields
    # one-element arrays. Parenthesized destructuring |(refs_str)| extracts
    # the captured String directly — without it, refs_str would be an Array.
    # @spec DEPENDENCY-DECLARATIONS-005 DEPENDENCY-DECLARATIONS-013
    def dependency_heading_pattern
      @dependency_heading_pattern ||= begin
        configured = @dependency_heading
        if configured.nil? && issue.respond_to?(:project)
          project = issue.project
          configured = ProjectConventions::IssueDependencies.heading(project:) if project
        end
        title = markdown_heading_text(configured.to_s)
        title ? Regexp.union(DEPENDENCY_HEADING_PATTERN, /\A#{Regexp.escape(title)}\z/i) : DEPENDENCY_HEADING_PATTERN
      end
    end

    def inline_excluded_heading_pattern
      Regexp.union(dependency_heading_pattern, CHILD_LISTING_HEADING_PATTERN)
    end

    def extract_removal_refs(text, local_numbers, cross_refs)
      markdown_sections(text, heading_pattern: dependency_heading_pattern).each do |section_body|
        extract_inline_removal_refs(section_body, local_numbers, cross_refs, contextual_exclusions: true)
      end

      inline_text = strip_markdown_sections(text, heading_pattern: inline_excluded_heading_pattern)
      extract_inline_removal_refs(inline_text, local_numbers, cross_refs, contextual_exclusions: true)
    end

    def extract_inline_removal_refs(text, local_numbers, cross_refs, contextual_exclusions:)
      scratch = contextual_exclusions ? without_markdown_code(text) : without_fenced_code(text)
      contextual_text = contextual_exclusions ? with_folded_list_continuations(scratch) : scratch
      contextual_text.scan(INLINE_REMOVAL_PATTERN) do |(refs_str)|
        next if contextual_exclusions && describes_another_issue?(contextual_text, Regexp.last_match.begin(0))

        refs_str.scan(CROSS_REPO_REF_PATTERN) do |owner, repo, number|
          cross_refs << [ owner.downcase, repo.downcase, number.to_i ]
        end
        stripped = refs_str.gsub(CROSS_REPO_REF_PATTERN, "")
        stripped.scan(ISSUE_REF_PATTERN) { |(num)| local_numbers << num.to_i }
      end
    end

    # Extracts refs from body using both dependency sections and inline patterns.
    # Only dependency-scoped text is parsed — incidental #N mentions (e.g. in a
    # "Notes" section) are intentionally ignored. Child/sub-issue listing
    # sections are stripped before inline extraction so dependency phrases
    # describing inter-sub-issue relationships are not attributed to the
    # current issue.
    def extract_body_refs(body, local_deps, cross_deps) # @spec DEPENDENCY-DECLARATIONS-004, DEPENDENCY-DECLARATIONS-009
      markdown_sections(body, heading_pattern: dependency_heading_pattern).each do |section_body|
        extract_section_refs(section_body, local_deps, cross_deps)
        extract_inline_refs(section_body, local_deps, cross_deps, contextual_exclusions: true)
      end

      inline_text = strip_markdown_sections(body, heading_pattern: inline_excluded_heading_pattern)
      extract_inline_refs(inline_text, local_deps, cross_deps, contextual_exclusions: true)
    end

    # Within a "## Dependencies" section, recognise deployment directives and
    # bare references only in Markdown list items. This keeps implementation
    # inventories in ordinary prose from becoming unintended prerequisites.
    def extract_section_refs(section_body, local_deps, cross_deps) # @spec DEPENDENCY-DECLARATIONS-001, DEPENDENCY-DECLARATIONS-002, DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-009, DEPENDENCY-DECLARATIONS-012
      scratch = without_contextual_dependency_clauses(without_markdown_code(section_body))
      scratch = scratch.gsub(NON_DEPENDENCY_PATTERN, "")

      extract_list_item_refs(scratch, local_deps, cross_deps, skip_directive_items: true)

      [ INLINE_DEPLOYMENT_PATTERN, SECTION_DEPLOYMENT_PATTERN ].each do |pattern|
        scratch.scan(pattern) do |(refs_str)|
          extract_all_refs(refs_str, local_deps, cross_deps, requires_deployment: true)
        end
        scratch = scratch.gsub(pattern, "")
      end
    end

    # Extracts bare refs from Markdown list items. Indented continuation lines
    # fold into the preceding item (CommonMark list semantics), so a wrapped
    # "- #41,\n  #42" item declares both refs. Fenced-code lines are skipped:
    # markdown_sections preserves them in the section body, but they are code,
    # not list structure.
    def extract_list_item_refs(text, local_deps, cross_deps, skip_directive_items: false) # @spec DEPENDENCY-DECLARATIONS-006, DEPENDENCY-DECLARATIONS-007, DEPENDENCY-DECLARATIONS-009
      item = nil
      continuation_indentation = nil

      each_markdown_line(text) do |line, in_fenced_code_block|
        next if in_fenced_code_block

        match = LIST_ITEM_PATTERN.match(line)
        if match
          flush_list_item(item, local_deps, cross_deps, skip_directive_items:)
          continuation_indentation = markdown_columns(match[1])
          item = match[2]
        elsif item && continuation_line?(line, continuation_indentation)
          item = "#{item} #{line.strip}"
        elsif !line.strip.empty?
          flush_list_item(item, local_deps, cross_deps, skip_directive_items:)
          item = nil
          continuation_indentation = nil
        end
      end

      flush_list_item(item, local_deps, cross_deps, skip_directive_items:)
    end

    def flush_list_item(item, local_deps, cross_deps, skip_directive_items:)
      return unless item
      return if skip_directive_items && item.match?(REVERSE_DIRECTION_BLOCKS_PATTERN)

      refs = if skip_directive_items && contains_dependency_directive?(item)
        bare_list_item_refs(item)
      else
        item
      end

      extract_all_refs(refs, local_deps, cross_deps, requires_deployment: false)
    end

    def contains_dependency_directive?(text)
      [ INLINE_DEPLOYMENT_PATTERN, INLINE_DEPENDS_PATTERN, SECTION_DEPLOYMENT_PATTERN ].any? do |pattern|
        text.scan(pattern).any?
      end
    end

    # Directives are extracted in the inline pass. Mask their spans here so
    # bare-ref extraction retains independent references from the same item.
    def bare_list_item_refs(item)
      item.dup.tap do |refs|
        [ INLINE_DEPLOYMENT_PATTERN, INLINE_DEPENDS_PATTERN, SECTION_DEPLOYMENT_PATTERN ].each do |pattern|
          item.to_enum(:scan, pattern).each do
            directive = Regexp.last_match
            mask_directive_span(refs, item, directive)
          end
        end
      end
    end

    def mask_directive_span(refs, item, directive)
      subject_start = directive_subject_start(item, directive.begin(0))
      start = subject_start || directive.begin(0)
      refs[start...directive.end(0)] = " " * (directive.end(0) - start)
    end

    def directive_subject_start(text, directive_start)
      prefix = text[0...directive_start]
      clause = prefix[(prefix.rindex(/[.!?;\n]/) || -1) + 1..]
      subject = clause.match(DIRECTIVE_SUBJECT_PATTERN)

      subject && prefix.length - clause.length + subject.begin(0)
    end

    def continuation_line?(line, indentation)
      return false unless line.match?(CONTINUATION_LINE_PATTERN)

      markdown_columns(line[/\A[ \t]*/]) >= indentation
    end

    # Tabs advance to the next four-column stop in CommonMark indentation.
    def markdown_columns(text)
      text.each_char.reduce(0) { |columns, char| char == "\t" ? columns + 4 - (columns % 4) : columns + 1 }
    end

    # Extracts refs from inline "Depends on" / "Blocked by" / deployment patterns.
    # Deployment-phrased matches are consumed first so the plain pattern does
    # not double-count them as non-deployment deps.
    def extract_inline_refs(text, local_deps, cross_deps, contextual_exclusions:) # @spec DEPENDENCY-DECLARATIONS-009
      scratch = contextual_exclusions ? without_markdown_code(text) : without_fenced_code(text)
      scratch = with_folded_list_continuations(scratch) if contextual_exclusions

      scratch = scratch.gsub(NON_DEPENDENCY_PATTERN, "")

      scratch.scan(INLINE_DEPLOYMENT_PATTERN) do |(refs_str)|
        next if contextual_exclusions && describes_another_issue?(scratch, Regexp.last_match.begin(0))

        extract_all_refs(refs_str, local_deps, cross_deps, requires_deployment: true)
      end
      scratch = scratch.gsub(INLINE_DEPLOYMENT_PATTERN, "")

      scratch.scan(INLINE_DEPENDS_PATTERN) do |(refs_str)|
        next if contextual_exclusions && describes_another_issue?(scratch, Regexp.last_match.begin(0))

        extract_all_refs(refs_str, local_deps, cross_deps, requires_deployment: false)
      end
    end

    def describes_another_issue?(text, directive_start)
      !contextual_subject_start(text, directive_start, coordinated: true).nil?
    end

    def contextual_subject_start(text, directive_start, include_current_issue: false, coordinated: false)
      # Only the immediately preceding subject can own a directive. Limit the
      # lookback so many directives in a long issue body stay linear to parse.
      lookback_start = [ directive_start - 256, 0 ].max
      prefix = text[lookback_start...directive_start]
      clause_start = (prefix.rindex(/[.!?;\n]/) || -1) + 1
      clause = prefix[clause_start..]
      immediate_subject = clause.match(DIRECTIVE_SUBJECT_PATTERN)
      # A bare #N after an earlier directive is usually that directive's
      # object. An explicit "Issue #N" names a new subject even in the same
      # sentence, so do not let the earlier directive hide its attribution.
      if immediate_subject
        preceding_directive = clause[0...immediate_subject.begin(0)].match?(DIRECTIVE_KEYWORD_PATTERN)
        named_subject = immediate_subject[0].match?(/\A(?:issue|pr|pull request)\s+#/i)
        return if preceding_directive && !named_subject
        return if !include_current_issue && immediate_subject[1].to_i == @current_issue_number

        return lookback_start + clause_start + immediate_subject.begin(0)
      end

      return unless coordinated

      # An earlier subject owns coordinated directives in the same clause,
      # such as "#4868 depends on #4863 and awaits deployment of #4761".
      subject = clause.match(CLAUSE_SUBJECT_PATTERN)
      return unless subject
      return if !include_current_issue && subject[1].to_i == @current_issue_number

      lookback_start + clause_start + subject.begin(0)
    end

    # A list item can contain both a bare declaration for this issue and a
    # sentence about another issue. Mask only the latter sentence so the bare
    # declaration remains eligible for section extraction.
    def without_contextual_dependency_clauses(text)
      visible = text.dup
      contextual_text = with_folded_list_continuations(text)
      patterns = [
        [ INLINE_REMOVAL_PATTERN, true ], [ NON_DEPENDENCY_PATTERN, true ],
        [ INLINE_DEPLOYMENT_PATTERN, false ], [ INLINE_DEPENDS_PATTERN, false ]
      ]
      patterns.each do |pattern, include_current_issue|
        contextual_text.to_enum(:scan, pattern).each do
          match = Regexp.last_match
          subject_start = contextual_subject_start(
            contextual_text, match.begin(0), include_current_issue: include_current_issue
          )
          next unless subject_start
          next if visible[subject_start] == " "

          clause_end = contextual_text.match(/[.!?;](?=\s|\z)|\n/, match.end(0))&.end(0) || text.length
          visible[subject_start...clause_end] = " " * (clause_end - subject_start)
        end
      end
      visible
    end

    # Preserve offsets while treating valid folded list-item lines as a single
    # clause. Contextual masking uses the resulting text only to find clauses;
    # list extraction still receives the original Markdown structure.
    def with_folded_list_continuations(text) # @spec DEPENDENCY-DECLARATIONS-006, DEPENDENCY-DECLARATIONS-009
      folded = text.dup
      indentation = nil
      offset = 0

      text.each_line do |line|
        match = LIST_ITEM_PATTERN.match(line)
        if match
          indentation = markdown_columns(match[1])
        elsif indentation && continuation_line?(line, indentation)
          replace_preceding_line_ending(folded, offset)
        elsif !line.strip.empty?
          indentation = nil
        end
        offset += line.length
      end

      folded
    end

    def replace_preceding_line_ending(text, offset)
      length = text[offset - 2...offset] == "\r\n" ? 2 : 1
      text[(offset - length)...offset] = " " * length
    end

    def without_markdown_code(text)
      mask_inline_code_spans(without_fenced_code(text))
    end

    def without_fenced_code(text)
      visible = +""
      each_markdown_line(text) do |line, in_fenced_code_block|
        visible << if in_fenced_code_block || FENCED_CODE_BLOCK_PATTERN.match?(line)
          line.gsub(/[^\r\n]/, " ")
        else
          line
        end
      end
      visible
    end

    def mask_inline_code_spans(text)
      runs = text.to_enum(:scan, /`+/).map do
        match = Regexp.last_match
        [ match.bytebegin(0), match.byteend(0), match[0].bytesize ]
      end
      return text if runs.empty?

      next_same_length = Array.new(runs.length)
      last_by_length = {}
      (runs.length - 1).downto(0) do |index|
        length = runs[index][2]
        next_same_length[index] = last_by_length[length]
        last_by_length[length] = index
      end

      result = String.new(encoding: text.encoding)
      cursor = 0
      index = 0
      while index < runs.length
        close_index = next_same_length[index]
        if close_index
          first = runs[index][0]
          finish = runs[close_index][1]
          result << text.byteslice(cursor...first)
          result << text.byteslice(first...finish).gsub(/[^\r\n]/, " ")
          cursor = finish
          index = close_index + 1
        else
          index += 1
        end
      end
      result << text.byteslice(cursor, text.bytesize - cursor)
    end

    # Extracts both cross-repo and local issue refs from a string of refs.
    # Cross-repo tuples are normalized to lowercase for consistent comparison
    # (e.g., removal of "Owner/Repo#1" matches addition of "owner/repo#1").
    # `requires_deployment: true` sets a sticky flag on the ref — once set,
    # it cannot be silently cleared by a later non-deployment mention of the
    # same ref (only explicit removal clears it).
    def extract_all_refs(text, local_deps, cross_deps, requires_deployment:)
      text.scan(CROSS_REPO_REF_PATTERN) do |owner, repo, number|
        key = [ owner.downcase, repo.downcase, number.to_i ]
        cross_deps[key] = true if requires_deployment
        cross_deps[key] = false unless cross_deps.key?(key)
      end

      stripped = text.gsub(CROSS_REPO_REF_PATTERN, "")
      stripped.scan(ISSUE_REF_PATTERN) do |(num)|
        n = num.to_i
        local_deps[n] = true if requires_deployment
        local_deps[n] = false unless local_deps.key?(n)
      end
    end

    # Returns a Hash mapping dep_issue_id => IssueDependency record for every
    # local dep persisted in this run (either reused from current_local_by_id
    # or freshly created). The record handle is needed by sync_cross_project_deps
    # so a later cross-repo ref for the same local issue can promote the dep's
    # requires_deployment flag without losing it.
    def sync_local_deps(local_deps, current_local_by_id, provenance)
      new_local_deps = {}
      return new_local_deps if local_deps.empty?

      referenced_numbers = local_deps.keys

      # Include pull requests so "Depends on #N" resolves when #N is a PR
      # in the same project. Blocking on an open PR is what the user
      # declared; blocking on a closed/merged PR is a satisfied dep and
      # ready_for_work will correctly not treat it as blocking — unless the
      # dep is deployment-flagged and the PR has not been marked deployed.
      project_issues = issue.project.issues
        .where(github_number: referenced_numbers)
        .index_by(&:github_number)

      existing_by_reference = dependencies_by_reference(current_local_by_id.values)
      source_key = [ issue.project.account_id, *issue_repository_key(issue.project) ]
      @missing_numbers = referenced_numbers.reject do |number|
        project_issues.key?(number) || existing_by_reference.key?([ *source_key, number ])
      end
      DependencyBackfillJob.perform_later(issue.project_id, @missing_numbers) if @missing_numbers.any?

      adj = adjacency || IssueDependency.account_adjacency(issue.project.account)

      referenced_numbers.flat_map do |number|
        existing_by_reference[[ *source_key, number ]]&.map(&:depends_on_issue) || [ project_issues[number] ].compact
      end.each do |dep_issue|
        number = dep_issue.github_number
        next if dep_issue.id == issue.id

        requires_deployment = local_deps[number]
        declaration = provenance[number]

        if (existing = current_local_by_id[dep_issue.id])
          update_dependency(existing, requires_deployment, declaration)
          new_local_deps[dep_issue.id] = existing
          next
        end

        next if would_create_cycle?(dep_issue)

        new_local_deps[dep_issue.id] = issue.issue_dependencies.create!(
          depends_on_issue: dep_issue,
          requires_deployment: requires_deployment,
          **provenance_attributes(declaration),
          cycle_provenance: "github_sync"
        )
        (adj[issue.id] ||= []) << dep_issue.id
      end

      new_local_deps
    end

    def sync_cross_project_deps(cross_deps, local_deps, current_state, new_local_deps, provenance) # @spec DEPENDENCY-DECLARATIONS-013
      current_local_by_id = current_state[:local_by_id]
      current_external_by_key = current_state[:external_by_key]
      resolved_ids = Set.new
      external_keys = Set.new
      return { resolved_ids: resolved_ids, external_keys: external_keys } if cross_deps.empty?

      account = issue.project.account
      adj = adjacency || IssueDependency.account_adjacency(account)

      cross_refs = cross_deps.keys
      existing_by_reference = dependencies_by_reference(current_local_by_id.values)
      project_lookup = build_project_lookup(account, cross_refs)
      issues_by_project = build_issue_lookup(project_lookup, cross_refs)

      cross_refs.each do |owner, repo, number|
        requires_deployment = cross_deps[[ owner, repo, number ]]
        declaration = provenance[:cross][[ owner, repo, number ]]
        project_key = [ owner.downcase, repo.downcase ]
        project = project_lookup[[ *project_key, number ]]
        # Preserve the deployment flag from a matching local ref so a plain
        # self-repo cross-ref (e.g. "Depends on owner/repo#N") cannot silently
        # downgrade a dep that a local "Awaits deployment of #N" already
        # promoted. Mirrors the stickiness contract enforced by merge_refs.
        if project_key == issue_repository_key(issue.project) && local_deps[number]
          requires_deployment = true
        end

        if (existing = existing_by_reference[[ account.id, *project_key, number ]])
          existing.each do |dependency|
            resolved_ids << dependency.depends_on_issue_id
            update_dependency(dependency, requires_deployment, declaration)
          end
          next
        end

        if project
          dep_issue = issues_by_project.dig(project.id, number)

          if dep_issue
            resolved_ids << dep_issue.id
            if (existing = current_local_by_id[dep_issue.id])
              update_dependency(existing, requires_deployment, declaration)
              next
            end
            # A local ref (e.g. "#123") earlier in the body may have already
            # created this dep without the deployment flag. Promote it here
            # instead of silently dropping the cross-repo ref's deployment
            # wording.
            if (just_created = new_local_deps[dep_issue.id])
              update_dependency(just_created, requires_deployment, declaration)
              next
            end
            next if would_create_cycle?(dep_issue)

            issue.issue_dependencies.create!(
              depends_on_issue: dep_issue,
              requires_deployment: requires_deployment,
              **provenance_attributes(declaration),
              cycle_provenance: "github_sync"
            )
            (adj[issue.id] ||= []) << dep_issue.id
            next
          end
        end

        # Store as external reference with normalized (downcased) owner/repo
        key = [ owner.downcase, repo.downcase, number ]
        external_keys << key
        if (existing = current_external_by_key[key])
          update_dependency(existing, requires_deployment, declaration)
          next
        end

        issue.issue_dependencies.create!(
          depends_on_owner: owner.downcase,
          depends_on_repo: repo.downcase,
          depends_on_number: number,
          requires_deployment: requires_deployment,
          **provenance_attributes(declaration)
        )
      end

      { resolved_ids: resolved_ids, external_keys: external_keys }
    end

    def update_dependency(dependency, requires_deployment, declaration)
      attributes = provenance_attributes(declaration).merge(requires_deployment:)
      return unless attributes.any? { |attribute, value| dependency.public_send(attribute) != value }

      dependency.update!(attributes)
    end

    def provenance_attributes(declaration)
      {
        declaration_source: declaration&.fetch(:source),
        declaration_url: declaration&.fetch(:url)
      }
    end

    def markdown_sections(text, heading_pattern:)
      sections = []
      buffer = nil

      each_markdown_line(text) do |line, in_fenced_code_block|
        if in_fenced_code_block
          buffer << line if buffer
          next
        end

        heading = markdown_heading_text(line)
        if heading
          sections << buffer.join if buffer
          buffer = heading.match?(heading_pattern) ? [] : nil
          next
        end

        buffer << line if buffer
      end

      sections << buffer.join if buffer
      sections
    end

    def strip_markdown_sections(text, heading_pattern:)
      output = +""
      skipping = false

      each_markdown_line(text) do |line, in_fenced_code_block|
        if in_fenced_code_block
          output << line unless skipping
          next
        end

        heading = markdown_heading_text(line)
        if heading
          skipping = heading.match?(heading_pattern)
          output << line unless skipping
          next
        end

        output << line unless skipping
      end

      output
    end

    def each_markdown_line(text)
      return enum_for(__method__, text) unless block_given?

      opening_fence = nil

      text.to_s.scan(/.*?(?:\r?\n|\z)/) do |line|
        yield line, opening_fence.present?
        opening_fence = updated_fence(line, opening_fence)
      end
    end

    def updated_fence(line, opening_fence)
      return FENCED_CODE_BLOCK_PATTERN.match(line)&.[](1) unless opening_fence

      closes_fenced_code_block?(line, opening_fence) ? nil : opening_fence
    end

    def closes_fenced_code_block?(line, opening_fence)
      closing_fence = CLOSING_FENCE_PATTERN.match(line)&.[](1)
      closing_fence && closing_fence[0] == opening_fence[0] && closing_fence.length >= opening_fence.length
    end

    def markdown_heading_text(line)
      match_data = MARKDOWN_HEADING_PATTERN.match(line)
      match_data[1] if match_data
    end

    # Batch-loads projects for all unique issue-repository pairs in cross_refs.
    def build_project_lookup(account, cross_refs)
      pairs = cross_refs
        .map { |owner, repo, _| [ owner.downcase, repo.downcase ] }
        .uniq

      projects = projects_for_issue_repositories(account, pairs)
      repository_lookup = projects.sort_by { |project| project.upstream_pr_target? ? 0 : 1 }.index_by do |project|
        issue_repository_key(project)
      end
      source_key = issue_repository_key(issue.project)

      cross_refs.to_h do |owner, repo, number|
        key = [ owner.downcase, repo.downcase, number ]
        project = (issue.project if key.first(2) == source_key)
        [ key, project || repository_lookup[key.first(2)] ]
      end
    end

    def projects_for_issue_repositories(account, pairs)
      return [] if pairs.empty?

      conditions = pairs.map do
        "(LOWER(owner) = ? AND LOWER(repo) = ?) OR LOWER(upstream_full_name) = ?"
      end.join(" OR ")
      values = pairs.flat_map { |owner, repo| [ owner, repo, "#{owner}/#{repo}" ] }
      account.projects.where(conditions, *values)
    end

    def dependencies_by_reference(dependencies)
      dependencies.group_by do |dependency|
        target = dependency.depends_on_issue
        [ target.project.account_id, *issue_repository_key(target.project), target.github_number ]
      end
    end

    def issue_repository_key(project)
      project.issue_target_repository.downcase.split("/", 2)
    end

    # Batch-loads issues for all resolved projects and referenced numbers
    def build_issue_lookup(project_lookup, cross_refs)
      refs_by_project_id = Hash.new { |h, k| h[k] = Set.new }

      cross_refs.each do |owner, repo, number|
        project = project_lookup[[ owner.downcase, repo.downcase, number ]]
        refs_by_project_id[project.id] << number if project
      end

      # Include pull requests so a fully-qualified self-reference like
      # "Depends on owner/repo#N" resolves to the local row when #N is a PR
      # rather than falling through to the external-dep branch (which
      # would block unconditionally). ready_for_work evaluates the target's
      # github_state, so closed/merged PRs correctly do not block.
      result = {}
      refs_by_project_id.each do |project_id, numbers|
        issues = Issue.where(project_id: project_id, github_number: numbers.to_a)
        result[project_id] = issues.index_by(&:github_number)
      end
      result
    end

    def remove_stale_local_deps(current_local_ids, new_local_ids)
      stale_ids = current_local_ids - new_local_ids
      return unless stale_ids.any?

      issue.issue_dependencies.where(depends_on_issue_id: stale_ids).delete_all
      # @spec OPERATOR-INBOX-010
      # Bulk deletion bypasses IssueDependency's commit callbacks.
      ActiveRecord.after_all_transactions_commit do
        Dashboard::CacheVersion.bump(issue.project.account, scope: Dashboard::CacheVersion::INBOX_SCOPE)
      end
    end

    def remove_stale_external_deps(current_external_keys, new_external_keys)
      stale_keys = current_external_keys - new_external_keys
      return if stale_keys.empty?

      deps_table = IssueDependency.arel_table
      combined = stale_keys.map do |owner, repo, number|
        deps_table[:depends_on_owner].eq(owner)
          .and(deps_table[:depends_on_repo].eq(repo))
          .and(deps_table[:depends_on_number].eq(number))
      end.reduce(:or)

      issue.issue_dependencies.where(combined).delete_all
    end

    def would_create_cycle?(dep_issue)
      cycle = Issues::DependencyCycle.call(
        IssueDependency.new(issue: issue, depends_on_issue: dep_issue, cycle_provenance: "github_sync")
      )
      return false unless cycle.cycle?

      Rails.logger.warn(
        message: "dependency_graph.cycle_rejected",
        account_id: issue.project.account_id,
        issue_id: issue.id,
        depends_on_issue_id: dep_issue.id,
        cycle_path: cycle.path,
        source: "github_sync"
      )
      true
    end
  end
end
