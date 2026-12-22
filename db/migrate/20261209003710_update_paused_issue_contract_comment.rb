# frozen_string_literal: true

class UpdatePausedIssueContractComment < ActiveRecord::Migration[8.1]
  def change
    change_column_comment :issues, :paused,
      from: "When true, mirrors the paid-paused GitHub label and excludes the issue from auto-pick. " \
            "PR review/escalation automation is not yet gated by this flag.",
      to: "Mirrors the paid-paused GitHub label; blocks issue auto-pick, " \
          "PR scans and unclaimed automatic PR repairs."
  end
end
