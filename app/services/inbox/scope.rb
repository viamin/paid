# frozen_string_literal: true

module Inbox
  # Applies the shared phase-relevance and personal-removal rules to entries.
  class Scope
    def self.call(...)
      new(...).call
    end

    def initialize(user:, entries:, scope: Inbox::Queue::ACTIONABLE_SCOPE)
      @user = user
      @entries = entries
      @scope = scope
    end

    # @spec INBOX-PHASE-RELEVANCE-002 @spec INBOX-PHASE-RELEVANCE-009
    def call
      annotate_entries
      return removed_entries if scope == Inbox::Queue::REMOVED_SCOPE
      return disabled_entries if scope == Inbox::Queue::DISABLED_PHASES_SCOPE

      actionable_entries.reject { |entry| suppressed_ids.include?(entry.id) }
    end

    private

    attr_reader :entries, :scope, :user

    def annotate_entries
      entries.each do |entry|
        entry.instance_variable_set(:@personally_removed, suppressed_ids.include?(entry.id))
      end
      return if governed_project_ids.empty?

      entries.each { |entry| entry.instance_variable_set(:@relevance, relevance_by_id.fetch(entry.id)) }
    end

    def removed_entries
      entries.select { |entry| suppressed_ids.include?(entry.id) }
    end

    def disabled_entries
      return [] if governed_project_ids.empty?

      entries.reject { |entry| relevance_by_id.fetch(entry.id).actionable? }
    end

    def actionable_entries
      return entries if governed_project_ids.empty?

      entries.select { |entry| relevance_by_id.fetch(entry.id).actionable? }
    end

    def relevance_by_id
      @relevance_by_id ||= Inbox::PhaseRelevance.for_entries(entries, governed_project_ids:)
    end

    def suppressed_ids
      @suppressed_ids ||= Inbox::Removals::Suppression.call(user:, entries:).to_set
    end

    def governed_project_ids
      @governed_project_ids ||= Automation::RolloutGuard.enabled_project_ids(
        entries.filter_map { |entry| entry.project&.id }.uniq
      )
    end
  end
end
