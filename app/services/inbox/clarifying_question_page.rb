# frozen_string_literal: true

module Inbox
  # Streams the high-volume clarifying-question lane in small, ordered batches.
  # The scan may visit preceding candidates to honour removals and relevance,
  # but it never retains their entry payloads after advancing the page.
  class ClarifyingQuestionPage
    PAGE_SIZE = 25
    CANDIDATE_BATCH_SIZE = 50

    Result = Data.define(:entries, :next_page, :last_page, :project_counts)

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
      matched = 0
      project_counts = Hash.new(0)
      each_candidate do |entry|
        project_counts[entry.project.id] += 1
        next unless selected_project?(entry)

        matched += 1
        next if matched <= page_offset
        next if visible.size > PAGE_SIZE

        visible << entry
      end
      Result.new(
        entries: visible.first(PAGE_SIZE),
        next_page: visible[PAGE_SIZE] ? page + 1 : nil,
        last_page: visible.empty? ? last_page(matched) : nil,
        project_counts:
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
        scoped_entries = Inbox::Scope.call(user:, entries:, scope:)
        Inbox::Search.call(entries: scoped_entries, query:).each { |entry| yield entry }
        offset += issues.size
      end
    end

    def page_offset
      (page - 1) * PAGE_SIZE
    end

    def last_page(matched)
      return if matched.zero?

      (matched + PAGE_SIZE - 1) / PAGE_SIZE
    end

    def ordered_issues
      @ordered_issues ||= Issue.joins(:project).preload(:project)
        .where(project_id: visible_project_ids, paid_state: "needs_input", github_state: "open")
        .order(Arel.sql("issues.needs_input_since #{sort == 'newest' ? 'DESC' : 'ASC'} NULLS LAST"))
        .order("projects.owner ASC", "projects.repo ASC", "issues.github_number ASC", "issues.id ASC")
    end

    def visible_project_ids
      @visible_project_ids ||= Inbox::Queue.new(user:).visible_project_ids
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

    def selected_project?(entry)
      projects.empty? || projects.any? { |project| project.id == entry.project.id }
    end
  end
end
