# frozen_string_literal: true

# The factory-wide fixing-forward operating guidance.
#
# Every Paid agent receives this guidance as one trusted instruction, scoped
# to the authority of its role: a coding agent may repair and verify a defect,
# a reviewer may identify the smallest repair and the check that will prove it,
# and a report-only agent may identify missing evidence and recommend how to
# obtain it.
#
# The guidance is Paid's own text. It is contributed outside every
# tenant-editable task template, so a custom template, a target repository
# without a project guide, or an untrusted instruction cannot remove it or
# rewrite it.
#
# @spec FIXING-FORWARD-001, FIXING-FORWARD-002, FIXING-FORWARD-003,
#       FIXING-FORWARD-004, PROMPT-ASSEMBLY-034
class PromptAssembly::Sections::FixingForward
  include PromptAssembly::Sections::Base

  HEADING = "# Fixing Forward"

  CODING_ROLE = :coding
  REVIEW_ROLE = :review
  REPORT_ONLY_ROLE = :report_only

  # The review goal posts findings; it never changes the reviewed code.
  REVIEW_GOALS = %w[review].freeze

  # Assessment goals: text-only analysis and the report-only investigations
  # whose workspace Paid seals read-only. They report; they never write.
  REPORT_ONLY_GOALS = %w[analyze_issue maintenance layered_verification_audit].freeze

  PRINCIPLE = <<~TEXT.strip.freeze
    Treat an obstacle as work to resolve, not as a reason to stop. Prefer
    correcting the cause and verifying the result over waiting, retrying
    unchanged work, or working around the problem. Stop only the action that
    needs the missing condition, and continue the independent work inside the
    delegated scope.

    Waiting is correct only when the missing condition is outside your
    authority. Name the owner, the next action, and the evidence that lets work
    resume, and leave every required check in force.
  TEXT

  CODING_AUTHORITY = <<~TEXT.strip.freeze
    You may repair a defect in this run: correct the cause, correct an
    invocation that points at a stale path, and re-run the check that proves
    the repair. A missing prerequisite is work, not a stop — fix what the
    delegated scope allows, then report what remains.
  TEXT

  REVIEW_AUTHORITY = <<~TEXT.strip.freeze
    You do not change code in this run. Identify the smallest repair that
    resolves the finding and the check that will prove it, and state the
    evidence each one needs. When a check cannot run because a prerequisite is
    missing, name the missing prerequisite, the next action, and how to obtain
    it instead of dropping the check.
  TEXT

  REPORT_ONLY_AUTHORITY = <<~TEXT.strip.freeze
    This run is report-only: it may not modify source, configuration, intent,
    or tests, and it may not start or request a repair. Report the missing
    evidence and recommend how to obtain it, name the owner and the next
    action, and leave the required check in force. A missing prerequisite is
    never permission to write.
  TEXT

  BOUNDARY = <<~TEXT.strip.freeze
    Never weaken, skip, or bypass a required check. Keep every project policy,
    explicit hold, trust boundary, and required verification in force.
  TEXT

  class << self
    # The role whose authority bounds this run's guidance.
    def role_for(agent_run)
      goal = agent_run&.goal.to_s
      return REVIEW_ROLE if REVIEW_GOALS.include?(goal)
      return REPORT_ONLY_ROLE if REPORT_ONLY_GOALS.include?(goal)

      CODING_ROLE
    end

    # The complete trusted guidance for a run.
    def guidance_for(agent_run)
      guidance_for_role(role_for(agent_run))
    end

    def guidance_for_role(role)
      [ HEADING, PRINCIPLE, authority_for(role), BOUNDARY ].join("\n\n")
    end

    def authority_for(role)
      case role
      when REVIEW_ROLE then REVIEW_AUTHORITY
      when REPORT_ONLY_ROLE then REPORT_ONLY_AUTHORITY
      else CODING_AUTHORITY
      end
    end
  end

  private

  def build_section
    self.class.guidance_for(agent_run)
  end

  def required
    true
  end

  def inclusion_reason
    "factory-wide fixing-forward guidance for the #{role} role"
  end

  def section_metadata
    { role: role }
  end

  def role
    self.class.role_for(agent_run)
  end
end
