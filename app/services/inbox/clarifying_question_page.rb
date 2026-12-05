# frozen_string_literal: true

module Inbox
  # Streams the high-volume clarifying-question lane in small, ordered batches.
  # The scan may visit preceding candidates to honour removals and relevance,
  # but it never retains their entry payloads after advancing the page.
  class ClarifyingQuestionPage
    PAGE_SIZE = 25
    CANDIDATE_BATCH_SIZE = 50

    Result = Data.define(:entries, :next_page, :last_page)

    def self.call(...)
      new(...).call
    end

    def initialize(user:, projects:, sort:, scope:, query:, page:)
      @user = user
      @projects = projects
      @sort = sort
      @scope = scope
      @query = query
      @page = page
    end

    # @spec OPERATOR-INBOX-028
    def call
      visible = []
      skipped = 0
      each_candidate do |entry|
        next unless matches_scope?(entry)
        if skipped < page_offset
          skipped += 1
          next
        end

        visible << entry
        break if visible.size > PAGE_SIZE
      end
      Result.new(
        entries: visible.first(PAGE_SIZE),
        next_page: visible[PAGE_SIZE] ? page + 1 : nil,
        last_page: visible.empty? ? last_page(skipped) : nil
      )
    end

    private

    attr_reader :page, :projects, :query, :scope, :sort, :user

    def each_candidate
      offset = 0
      loop do
        issues = ordered_issues.offset(offset).limit(CANDIDATE_BATCH_SIZE).to_a
        break if issues.empty?

        entries = issues.filter_map { |issue| entry_for(issue) }
        entries_by_id = entries.index_by(&:id)
        Inbox::PhaseOwnership.for_entries(entries).each do |entry_id, ownership|
          entries_by_id.fetch(entry_id).instance_variable_set(:@phase_ownership, ownership)
        end
        @governed_project_ids = governed_project_ids(entries)
        relevance = Inbox::PhaseRelevance.for_entries(entries, governed_project_ids: @governed_project_ids)
        suppressed = Inbox::Removals::Suppression.call(user:, entries:).to_a
        Inbox::Search.call(entries:, query:).each do |entry|
          entry.instance_variable_set(:@relevance, relevance.fetch(entry.id))
          entry.instance_variable_set(:@personally_removed, suppressed.include?(entry.id))
          yield entry
        end
        offset += issues.size
      end
    end

    def page_offset
      (page - 1) * PAGE_SIZE
    end

    def last_page(skipped)
      return if skipped.zero?

      (skipped + PAGE_SIZE - 1) / PAGE_SIZE
    end

    def ordered_issues
      @ordered_issues ||= Issue.joins(:project).preload(:project)
        .where(project_id: project_ids, paid_state: "needs_input", github_state: "open")
        .order(Arel.sql("issues.needs_input_since #{sort == 'newest' ? 'DESC' : 'ASC'} NULLS LAST"))
        .order("projects.owner ASC", "projects.repo ASC", "issues.github_number ASC", "issues.id ASC")
    end

    def project_ids
      visible_ids = Inbox::Queue.new(user:).visible_project_ids
      return visible_ids if projects.empty?

      visible_ids.intersection(projects.map(&:id))
    end

    def entry_for(issue)
      questions = Inbox::Queue.questions_for(issue)
      return if questions.empty?

      Inbox::Queue::Entry.new(
        id: "#{Inbox::Queue::CLARIFYING_QUESTIONS_KIND}:#{issue.id}", kind: Inbox::Queue::CLARIFYING_QUESTIONS_KIND,
        project: issue.project, issue:, record: issue, waiting_since: issue.needs_input_since,
        questions:, tasks: [], summary_text: nil, title_text: nil, action_url: nil
      )
    end

    def governed_project_ids(entries)
      Automation::RolloutGuard.enabled_project_ids(entries.filter_map { |entry| entry.project&.id }.uniq)
    end

    def matches_scope?(entry)
      governed = @governed_project_ids.include?(entry.project.id)
      return personally_removed?(entry) if scope == Inbox::Queue::REMOVED_SCOPE
      return governed && !entry.relevance.actionable? if scope == Inbox::Queue::DISABLED_PHASES_SCOPE

      (!governed || entry.relevance.actionable?) && !personally_removed?(entry)
    end

    def personally_removed?(entry)
      entry.instance_variable_get(:@personally_removed)
    end
  end
end
