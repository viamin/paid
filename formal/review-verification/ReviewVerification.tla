-------------------------- MODULE ReviewVerification --------------------------
EXTENDS Naturals, FiniteSets

\* @spec FOCUSED-RUN-014 FOCUSED-RUN-021
\* One PR with a durable no-change assessment. Worker 0 means no live owner.
CONSTANTS Recover, CrashOnly, MaxRetries, Workers
VARIABLE s

Reasons == {"VerificationExhausted", "EvidenceUnavailable", "FollowupExhausted",
            "ResolutionUnconfirmed", "AutomationWithdrawn"}
Actions == [VerificationExhausted |-> "RetryVerification",
            EvidenceUnavailable |-> "RecheckEvidence",
            FollowupExhausted |-> "RestartFollowup",
            ResolutionUnconfirmed |-> "ReviewResolution",
            AutomationWithdrawn |-> "Reauthorize"]
RestartActions == {Actions[r] : r \in Reasons}
Queued == {"VerificationQueued", "FollowupQueued"}
Phases == {"Pending", "Unavailable", "Inconclusive", "Followup",
           "Authorized", "Resolved", "Inbox"} \cup Queued
Work == {"Pending", "Followup", "Authorized"}
Scope == <<s.head, s.feedback>>
Fresh == s.captured = Scope

Initial(head, feedback, worker, pulse) ==
    [phase |-> "Pending", owner |-> worker, head |-> head, feedback |-> feedback,
     captured |-> <<head, feedback>>, retries |-> 0, focused |-> FALSE,
     reason |-> "None", action |-> "None", notified |-> FALSE, pulse |-> pulse,
     enabled |-> TRUE]

Init == s = Initial(0, 0, 1, FALSE)
NewScope == [Initial(s.head, s.feedback, 0, s.pulse) EXCEPT !.phase = "VerificationQueued",
              !.enabled = s.enabled]

\* A scan can observe a parked PR without changing its durable assessment.
\* Toggling pulse makes healthy polling observable in TLC's counterexample.
Park == [s EXCEPT !.pulse = ~@]

Pause(reason) ==
    [s EXCEPT !.phase = "Inbox", !.owner = 0, !.reason = reason,
              !.action = Actions[reason], !.notified = TRUE]

\* A new scope may arrive while old work is in flight. Keep the old capture
\* until the worker checks it, so a stale result can race with a new revision.
ChangeScope ==
    /\ ~CrashOnly /\ s.phase # "Resolved"
    /\ \/ /\ s.head = 0 /\ s' = [s EXCEPT !.head = 1]
       \/ /\ s.feedback = 0 /\ s' = [s EXCEPT !.feedback = 1]

\* A failed worker leaves the durable pending record behind. Expiry is
\* abstracted as the loss of the owner. A live owner cannot be reclaimed.
Withdraw ==
    /\ ~CrashOnly /\ s.enabled /\ s.phase \notin {"Resolved", "Inbox"}
    /\ s' = [s EXCEPT !.enabled = FALSE]

Crash ==
    /\ s.phase \in (IF CrashOnly THEN {"Pending"} ELSE {"Pending", "Authorized"}) /\ s.owner # 0
    /\ s' = [s EXCEPT !.owner = 0]

Retry ==
    IF s.retries < MaxRetries
    THEN [s EXCEPT !.phase = "VerificationQueued"]
    ELSE IF Recover THEN Pause("VerificationExhausted") ELSE Park

Scan ==
    /\ s.owner = 0 /\ s.phase \notin (Queued \cup {"Resolved", "Inbox"})
    /\ s' = CASE ~s.enabled -> Pause("AutomationWithdrawn")
              [] s.phase = "Inconclusive" /\ s.feedback = s.captured[2] /\ ~Fresh ->
                   Pause("FollowupExhausted")
              [] ~Fresh -> NewScope
              [] s.phase = "Authorized" /\ Recover -> Pause("ResolutionUnconfirmed")
              [] s.phase = "Unavailable" -> Retry
              [] s.phase = "Pending" /\ Recover -> Retry
              [] s.phase = "Inconclusive" /\ ~s.focused ->
                   [s EXCEPT !.phase = "FollowupQueued", !.focused = TRUE]
              [] s.phase = "Inconclusive" /\ Recover -> Pause("FollowupExhausted")
              [] OTHER -> Park

\* Two workers compete for a single atomic queue claim. A focused follow-up
\* has its own admission limit and returns to assessment if it makes no change.
Claim(worker) ==
    /\ s.phase \in Queued /\ s.owner = 0 /\ Fresh /\ s.enabled
    /\ s' = [s EXCEPT !.owner = worker,
             !.retries = IF s.phase = "VerificationQueued" THEN @ + 1 ELSE @,
             !.phase = IF s.phase = "FollowupQueued" THEN "Followup" ELSE "Pending"]

Dispatch == \E worker \in Workers : Claim(worker)

Assess ==
    /\ s.phase = "Pending" /\ s.owner # 0 /\ Fresh /\ s.enabled
    /\ \/ s' = [s EXCEPT !.phase = "Authorized"]
       \/ /\ ~CrashOnly
          /\ \/ s' = [s EXCEPT !.phase = "Unavailable", !.owner = 0]
             \/ s' = [s EXCEPT !.phase = "Inconclusive", !.owner = 0]
             \/ /\ Recover /\ s' = Pause("EvidenceUnavailable")

Followup ==
    /\ s.phase = "Followup" /\ s.owner # 0 /\ Fresh /\ s.enabled
    /\ s' = [s EXCEPT !.phase = "Pending"]

Resolve ==
    /\ s.phase = "Authorized" /\ s.owner # 0 /\ Fresh /\ s.enabled
    /\ s' = [s EXCEPT !.phase = "Resolved", !.owner = 0]

DiscardStale ==
    /\ ~Fresh /\ s.enabled /\ s.phase \in (Work \cup Queued)
    /\ s' = NewScope

StopWithdrawn ==
    /\ ~s.enabled /\ s.phase \in (Work \cup Queued)
    /\ s' = Pause("AutomationWithdrawn")

\* The operator may leave a notification unread. A restart is an explicit
\* attempt, preserving the spent automatic allowances on the same scope.
Restart(action) ==
    /\ s.phase = "Inbox" /\ s.notified /\ s.action = action
    /\ s' = [s EXCEPT !.phase = IF action = "RestartFollowup" /\ Fresh THEN "Followup" ELSE "Pending",
              !.owner = 1, !.captured = Scope, !.notified = FALSE, !.enabled = TRUE,
              !.reason = "None", !.action = "None"]

UserAction == \E action \in RestartActions : Restart(action)
WorkerStep == Assess \/ Crash \/ Followup \/ Resolve \/ DiscardStale \/ StopWithdrawn
Next == Scan \/ Dispatch \/ WorkerStep \/ ChangeScope \/ Withdraw \/ UserAction
Spec == Init /\ [][Next]_s /\ WF_s(Scan) /\ WF_s(Dispatch) /\ WF_s(WorkerStep)

TypeOK ==
    /\ s.phase \in Phases /\ s.owner \in Workers \cup {0}
    /\ s.head \in 0..1 /\ s.feedback \in 0..1 /\ s.captured \in (0..1) \X (0..1)
    /\ s.retries \in 0..MaxRetries /\ s.focused \in BOOLEAN /\ s.pulse \in BOOLEAN
    /\ s.reason \in Reasons \cup {"None"} /\ s.action \in RestartActions \cup {"None"}
    /\ s.notified \in BOOLEAN /\ s.enabled \in BOOLEAN

InboxActionable ==
    /\ (s.phase = "Inbox") = s.notified
    /\ s.phase = "Inbox" => /\ s.reason \in Reasons /\ s.action = Actions[s.reason]
                           /\ ENABLED Restart(s.action)
    /\ s.phase # "Inbox" => s.reason = "None" /\ s.action = "None"

SingleClaim ==
    /\ s.owner # 0 => s.phase \in Work /\ ~ENABLED Dispatch
    /\ s.phase \in Queued => s.owner = 0
    /\ s.phase = "FollowupQueued" => s.focused

FreshResolution == s.phase = "Resolved" => Fresh /\ s.enabled
NoSilentStall == (s.phase \notin {"Inbox", "Resolved"}) ~> (s.phase \in {"Inbox", "Resolved"})
RestartUnblocks ==
    [][UserAction => /\ s'.phase \in Work /\ s'.owner # 0 /\ ~s'.notified
                     /\ s'.retries = s.retries /\ s'.focused = s.focused]_s

\* A duplicate scan cannot refill an allowance for the same captured scope.
BoundedAdmission ==
    [][s'.captured = s.captured =>
        /\ s'.retries >= s.retries
        /\ s'.retries > s.retries => s.phase = "VerificationQueued" /\ s'.phase = "Pending" /\ s'.retries = s.retries + 1
        /\ s.focused => s'.focused
        /\ s'.phase = "FollowupQueued" /\ s.phase # "FollowupQueued" => ~s.focused]_s
=============================================================================
