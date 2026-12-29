--------------------------- MODULE AgentLifecycle ---------------------------
EXTENDS Naturals

CONSTANTS Profile, Scenario, Repair

\* @spec AGENT-RETRY-020. One outstanding request, including its successors.
\* "claimed" is a queued run with a workflow id. "inbox" is a work-item
\* state, not an AgentRun status. Keep the last status even after handoff.
Statuses == {"queued", "running", "paused", "waiting_recovery", "completed",
             "no_output", "failed", "cancelled", "timeout", "token_budget_exceeded",
             "retried", "auth_expired", "rate_limited"}
Flags == {"auto_pick", "auto_enhance", "auto_scan_prs", "auto_fix_merge_conflicts",
          "auto_merge", "automation_on_label", "retry_failed_manual_runs",
          "issue_preparation", "coding", "merge"}
Profiles == CASE Profile = "Live" -> {Flags \ {"auto_enhance", "issue_preparation"}}
              [] Profile = "AllOn" -> {Flags}
              [] Profile = "AllOff" -> {{}}
              [] Profile = "Matrix" -> SUBSET Flags

Cases == {"Delivery", "Label", "Manual", "Stale", "StalePause", "Clarification",
          "Rate", "Capacity", "NoHost", "PausedPR", "Held", "Replacement",
          "Closure", "MissingJob", "MissingDelivery", "PausedOwner", "Exhausted", "Revoked"}
Starts == IF Scenario = "All" THEN Cases ELSE {Scenario}
Goals == {"analyze_issue", "create_pr", "review", "fix_conflict", "merge", "create_feature"}
Commands == [r \in {"clarification", "budget", "credentials", "retry", "disabled",
                    "capacity", "preserved", "closure", "paused", "stale", "cancelled",
                    "no_output", "merge", "no_artifact", "paused_pr", "no_host", "operator_limit"} |->
    CASE r = "clarification" -> "answer_and_resume"
      [] r = "budget" -> "approve_budget_and_retry"
      [] r = "credentials" -> "reauthorize_and_retry"
      [] r = "retry" -> "approve_new_attempt"
      [] r = "disabled" -> "start_manually"
      [] r = "capacity" -> "assign_runner_and_resume"
      [] r = "preserved" -> "inspect_preserved_work"
      [] r = "no_artifact" -> "authorize_fresh_implementation"
      [] r = "paused_pr" -> "unpause_pr_and_resume"
      [] r = "no_host" -> "select_compatible_host"
      [] r = "closure" -> "request_operator_recovery"
      [] r = "paused" -> "unpause_and_request_recovery"
      [] r = "operator_limit" -> "approve_additional_recovery"
      [] r = "stale" -> "release_claim_and_retry"
      [] r = "cancelled" -> "restart_cancelled_run"
      [] r = "no_output" -> "review_result_and_retry"
      [] r = "merge" -> "approve_merge"]

VARIABLE s

\* Trusted auto-pick label only. Hard phase gates still apply. Manual
\* retries keep their own authority and do not depend on auto-pick.
PickEnabled(f, kind) ==
    "coding" \in f /\ (IF kind \in {"Label", "Replacement"} THEN "automation_on_label" \in f
                      ELSE "auto_pick" \in f)
Enabled(f, goal, kind) ==
    CASE goal = "analyze_issue" -> {"auto_enhance", "issue_preparation"} \subseteq f /\
            PickEnabled(f, kind)
      [] goal = "create_pr" -> PickEnabled(f, kind)
      [] goal = "review" -> {"auto_scan_prs", "coding"} \subseteq f
      [] goal = "fix_conflict" -> {"auto_fix_merge_conflicts", "coding"} \subseteq f
      [] goal = "merge" -> {"auto_merge", "merge"} \subseteq f

Init ==
    \E f \in Profiles, k \in Starts :
      LET closure == k \in {"Closure", "MissingJob", "MissingDelivery", "PausedOwner", "Exhausted"}
          held == k \in {"Held", "Replacement"}
          goal == CASE k = "Clarification" -> "create_feature"
                    [] k = "PausedPR" -> "fix_conflict"
                    [] k \in {"Delivery", "Label"} /\ Enabled(f, "analyze_issue", k) -> "analyze_issue"
                    [] OTHER -> "create_pr"
      IN s = [flags |-> f, kind |-> k, goal |-> goal,
              step |-> CASE closure -> "recovery"
                        [] held -> "held"
                        [] k \in {"Manual", "Clarification", "StalePause"} -> "retry"
                        [] k = "Revoked" -> "claimed"
                        [] OTHER -> "admit",
              status |-> CASE closure -> "waiting_recovery"
                          [] held -> "timeout"
                          [] k = "Manual" -> "failed"
                          [] k \in {"Clarification", "StalePause"} -> "paused"
                          [] k = "Revoked" -> "queued"
                          [] OTHER -> "none",
              authority |-> IF k = "Manual" THEN "manual" ELSE "automatic",
              count |-> CASE k = "MissingJob" -> 11 [] k = "Exhausted" -> 20 [] OTHER -> 0,
              operatorAttempts |-> IF k = "Exhausted" THEN 5 ELSE 0,
              deferrals |-> 0, prPaused |-> k = "PausedPR",
              reason |-> "none", command |-> "none", notified |-> FALSE, poll |-> FALSE]

TypeOK ==
    /\ s.flags \subseteq Flags /\ s.kind \in Cases /\ s.goal \in Goals
    /\ s.status \in Statuses \cup {"none"}
    /\ s.step \in {"admit", "queue", "claimed", "run", "retry", "successor", "held",
                   "parked", "recovery", "inspect", "merge", "inbox", "done"}
    /\ s.authority \in {"automatic", "manual", "operator"}
    /\ s.count \in 0..20 /\ s.operatorAttempts \in 0..5
    /\ s.deferrals \in 0..5 /\ s.prPaused \in BOOLEAN
    /\ s.notified \in BOOLEAN /\ s.poll \in BOOLEAN
    /\ (s.step \in {"queue", "claimed"} => s.status = "queued")
    /\ (s.step = "run" => s.status = "running")
    /\ (s.step = "parked" => s.status = "rate_limited")
    /\ (s.step = "recovery" => s.status = "waiting_recovery")
    /\ (s.reason \in {"capacity", "no_host"} => s.status = "paused" /\ s.deferrals = 5)
    /\ (s.reason = "paused_pr" => s.status = "queued" /\ s.prPaused)

Move(step, status) == s' = [s EXCEPT !.step = step, !.status = status]
Queue == Move("queue", "queued")
Inbox(reason) ==
    s' = [s EXCEPT !.step = "inbox", !.reason = reason, !.notified = TRUE,
                   !.command = IF ~Repair /\ reason \in {"paused", "operator_limit"} THEN "none"
                               ELSE Commands[reason]]

\* The bit records a completed sweep. Even a fair scheduler can keep
\* polling without changing any durable work state.
Poll == s' = [s EXCEPT !.poll = ~@]
Admit ==
    /\ s.step = "admit"
    /\ IF Enabled(s.flags, s.goal, s.kind)
       THEN IF s.goal = "merge" THEN Move("merge", s.status) ELSE Queue
       ELSE IF ~Repair /\ s.kind = "Revoked" THEN Poll
            ELSE Inbox(IF s.goal = "merge" THEN "merge" ELSE "disabled")

Held ==
    /\ s.step = "held"
    /\ IF Repair THEN Inbox("preserved")
       ELSE IF s.kind = "Replacement" /\ {"automation_on_label", "coding"} \subseteq s.flags
            THEN Queue ELSE Poll

Deferral(reason) ==
    IF ~Repair THEN IF reason = "no_host" THEN Poll ELSE Move("parked", "rate_limited")
    ELSE IF s.deferrals = 4 THEN
        s' = [s EXCEPT !.step = "inbox", !.status = "paused", !.deferrals = 5,
                 !.reason = reason, !.notified = TRUE, !.command = Commands[reason]]
    ELSE s' = [s EXCEPT !.deferrals = @ + 1,
                 !.step = IF reason = "no_host" THEN "queue" ELSE "parked",
                 !.status = IF reason = "no_host" THEN "queued" ELSE "rate_limited"]

Claim ==
    /\ s.step = "queue"
    /\ LET denied == s.goal = "create_pr"
       IN CASE s.prPaused /\ s.authority = "automatic" ->
                   IF Repair THEN Inbox("paused_pr") ELSE Poll
             [] s.kind = "NoHost" /\ denied ->
                   Move("claimed", "queued") \/ Deferral("no_host")
             [] s.kind = "Capacity" /\ denied ->
                   Move("claimed", "queued") \/ Deferral("capacity")
             [] OTHER -> Move("claimed", "queued")

Dequeue ==
    /\ s.step = "claimed"
    /\ CASE s.kind = "Revoked" /\ s.authority = "automatic" ->
              s' = [s EXCEPT !.step = "admit", !.status = "cancelled", !.flags = @ \ {"coding"}]
          [] s.kind = "Replacement" /\ s.authority = "automatic" -> Move("held", "cancelled")
          [] s.kind = "Stale" /\ s.goal = "create_pr" /\ s.authority = "automatic" ->
              IF s.count < 2 THEN s' = [s EXCEPT !.step = "queue", !.count = @ + 1]
              ELSE Inbox("stale")
          [] OTHER -> Move("run", "running")

\* A completed run hands responsibility to a new goal. PR scan outcomes
\* here are clean or conflicting. Review verification has its own model.
Handoff(goal) ==
    s' = [s EXCEPT !.goal = goal, !.step = "admit", !.status = "completed",
                   !.authority = "automatic", !.count = 0, !.operatorAttempts = 0, !.deferrals = 0]
Success ==
    CASE s.goal = "analyze_issue" -> Handoff("create_pr")
      [] s.goal = "create_pr" -> Handoff("review")
      [] s.goal = "create_feature" -> Move("done", "completed")
      [] s.goal = "review" -> Handoff("merge") \/ Handoff("fix_conflict")
      [] s.goal = "fix_conflict" -> Handoff("merge")

\* Isolate failure lineages so a manual retry cap, stale claim and rate
\* limit are not treated as a single interchangeable attempt budget.
Run ==
    /\ s.step = "run"
    /\ CASE s.authority = "operator" -> Success \/ Move("retry", "failed")
          [] s.kind = "StalePause" /\ s.goal = "create_pr" -> Move("retry", "paused") \/ Success
          [] s.kind = "Rate" /\ s.goal = "create_pr" -> Move("parked", "rate_limited") \/ Success
          [] s.kind = "Manual" /\ s.goal = "create_pr" -> Move("retry", "failed") \/ Success
          [] s.kind \in {"Delivery", "Label"} /\ s.goal = "create_pr" ->
                \/ Success
                \/ Move("retry", "failed")
                \/ Move("retry", "timeout")
                \/ Move("retry", "no_output")
                \/ Move("retry", "token_budget_exceeded")
                \/ Move("retry", "auth_expired")
                \/ Move("retry", "cancelled")
                \/ Move("held", "timeout")
                \/ Move("recovery", "waiting_recovery")
          [] OTHER -> Success

Retry ==
    /\ s.step = "retry"
    /\ CASE s.status = "paused" /\ s.kind = "Clarification" -> Inbox("clarification")
          [] s.status = "paused" ->
              IF s.count >= 2 THEN Inbox("stale")
              ELSE IF ~Enabled(s.flags, s.goal, s.kind) THEN Move("admit", "cancelled")
                   ELSE s' = [s EXCEPT !.step = "queue", !.status = "queued", !.count = @ + 1]
          [] s.status = "auth_expired" -> Inbox("credentials")
          [] s.status = "token_budget_exceeded" -> Inbox("budget")
          [] s.status = "cancelled" -> Inbox("cancelled")
          [] s.status = "no_output" -> Inbox("no_output")
          [] s.authority = "operator" -> Inbox("retry")
          [] s.authority = "manual" /\ "retry_failed_manual_runs" \notin s.flags -> Inbox("disabled")
          [] s.kind = "Rate" -> Inbox("retry")
          [] s.count >= (IF s.authority = "manual" THEN 3 ELSE 10) -> Inbox("retry")
          [] OTHER -> s' = [s EXCEPT !.status = "retried", !.step = "successor", !.count = @ + 1]

\* Capacity parking does not charge stale_requeue_count. The proposed
\* threshold counts deferrals separately from the ordinary five requeues.
Parked ==
    /\ s.step = "parked"
    /\ IF s.kind = "Capacity"
       THEN Queue
       ELSE IF s.count = 5 THEN Move("retry", "failed")
            ELSE s' = [s EXCEPT !.step = "queue", !.status = "queued", !.count = @ + 1]

Recovery ==
    /\ s.step = "recovery"
    /\ CASE s.authority = "operator" ->
              Handoff("review") \/ Inbox(IF s.operatorAttempts = 5 THEN "operator_limit" ELSE "closure")
          [] s.operatorAttempts = 5 -> Inbox("operator_limit")
          [] s.kind = "PausedOwner" -> Inbox("paused")
          [] s.kind = "MissingJob" -> IF Repair THEN Inbox("closure") ELSE Poll
          [] s.kind = "MissingDelivery" ->
              IF ~Repair THEN Poll
              ELSE IF Enabled(s.flags, "create_pr", s.kind)
                   THEN s' = [s EXCEPT !.kind = "Closure"] ELSE Inbox("closure")
          [] s.count = 20 \/ ~Enabled(s.flags, "create_pr", s.kind) -> Inbox("closure")
          [] OTHER -> Handoff("review") \/ s' = [s EXCEPT !.count = @ + 1]

Automatic ==
    \/ Admit \/ Held \/ Claim \/ Dequeue \/ Run \/ Retry \/ Parked \/ Recovery
    \/ s.step = "successor" /\ Queue
    \/ s.step = "inspect" /\ (Handoff("review") \/ Inbox("no_artifact"))
    \/ s.step = "merge" /\ Move("done", "completed")

\* A command includes the prerequisite human decision, e.g. restoring
\* credentials. An inspection or recovery uses the original run, not a
\* fresh implementation attempt. No fairness assumption on the operator.
Restart(command) ==
    /\ s.step = "inbox" /\ s.notified /\ command = Commands[s.reason] /\ command = s.command
    /\ LET next == CASE s.reason = "clarification" -> "run"
                     [] s.reason = "preserved" -> "inspect"
                     [] s.reason \in {"closure", "paused", "operator_limit"} -> "recovery"
                     [] s.goal = "merge" -> "merge"
                     [] OTHER -> "queue"
       IN s' = [s EXCEPT !.step = next,
                          !.authority = IF s.reason \in {"capacity", "no_host", "paused_pr"}
                                       THEN s.authority ELSE "operator",
                          !.prPaused = IF s.reason = "paused_pr" THEN FALSE ELSE @,
                          !.deferrals = IF s.reason \in {"capacity", "no_host"} THEN 0 ELSE @,
                          !.operatorAttempts = IF s.reason = "operator_limit" THEN 5
                                               ELSE IF next = "recovery" THEN @ + 1 ELSE @,
                          !.status = CASE next = "run" -> "running"
                                        [] next = "queue" -> "queued"
                                        [] OTHER -> s.status,
                          !.notified = FALSE, !.reason = "none", !.command = "none"]

Next == Automatic \/ Restart(s.command)
Spec == Init /\ [][Next]_s /\ WF_s(Automatic)

Authorized ==
    (s.authority = "automatic" /\ s.step \in {"queue", "run", "merge", "successor"})
    => Enabled(s.flags, s.goal, s.kind)
InboxActionable ==
    s.step = "inbox" => (s.notified /\ s.reason \in DOMAIN Commands /\ ENABLED Restart(s.command))
RecoveryBudget ==
    s.step = "recovery" /\ s.authority = "operator" => s.operatorAttempts \in 1..5
NoSilentStall == (s.step \notin {"inbox", "done"}) ~> (s.step \in {"inbox", "done"})
RestartUnblocks == [][Restart(s.command) => (s'.step \in {"queue", "run", "inspect", "recovery", "merge"}
                                          /\ ~s'.notified /\ s'.count = s.count)]_s
PreserveWork == [][Restart(s.command) /\ s.reason = "preserved" =>
                   (s'.step = "inspect" /\ s'.status = s.status)]_s
OperatorLimit == [][s'.step = "recovery" /\ s'.authority = "operator" /\ s.operatorAttempts = 5 =>
                     Restart("approve_additional_recovery")]_s
=============================================================================
