# frozen_string_literal: true

module ExceptionHandler
  # Keeps an incident repair target in the source issue so the normal
  # revision-bound closeout inventory can assess it. The target's meaning is
  # authored by the trusted enhancement agent; this class only recognizes and
  # publishes its bounded representation.
  class RepairTarget
    HEADING = "## Repair acceptance target"
    PENDING = "Pending trusted incident analysis."

    def self.call(...) = new(...).call

    def self.pending?(issue)
      incident_for(issue).present? && !established?(issue.body)
    end

    def self.incident_for(issue)
      return unless issue&.project_id && issue.github_number

      ExceptionIncident.find_by(project_id: issue.project_id, github_issue_number: issue.github_number)
    end

    def self.established?(body)
      body.to_s.match?(/^#{Regexp.escape(HEADING)}\n(?!#{Regexp.escape(PENDING)})/)
    end

    def initialize(issue:, client:, target:)
      @issue = issue
      @client = client
      @target = target.to_s.strip
    end

    # @spec EXCEPTION-NOTIFY-005
    def call
      return if @target.blank? || !self.class.pending?(@issue)

      remote = @client.issue(@issue.project.full_name, @issue.github_number)
      body = replace_pending_target(remote.body.to_s)
      @client.update_issue(@issue.project.full_name, @issue.github_number, body: body)
      @issue.update!(body: body)
      body
    end

    private

    def replace_pending_target(body)
      body.sub("#{HEADING}\n#{PENDING}", "#{HEADING}\n\n- #{@target}")
    end
  end
end
