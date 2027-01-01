------------------------------ MODULE ReviewOOM ------------------------------
EXTENDS Naturals

\* @spec FOCUSED-RUN-020
\* Experiment after the focused coding allowance is spent. The captured
\* head and trusted thread versions stay fixed until Invalidate retires them.
CONSTANTS Policy, MaxRetries
VARIABLE s

Failures == {"OOM", "Unknown", "Permanent", "Inconclusive"}

Init ==
    \E spent \in 0..MaxRetries, available \in BOOLEAN,
        candidates \in 0..MaxRetries, failure \in Failures :
        s = [phase |-> "Unavailable", failure |-> failure, attempts |-> spent,
            candidates |-> candidates, eligible |-> available, current |-> TRUE,
            enabled |-> TRUE, supported |-> FALSE, pulse |-> FALSE]

\* Paid selects an unused eligible verifier.
Recoverable ==
    /\ s.failure = "OOM" /\ s.eligible /\ s.current /\ s.enabled
    /\ s.attempts < MaxRetries /\ s.candidates > 0

Scan ==
    /\ s.phase = "Unavailable" /\ s.current /\ s.enabled
    /\ s' = IF Policy = "Adjusted" /\ Recoverable
            THEN [s EXCEPT !.phase = "Queued"]
            ELSE [s EXCEPT !.phase = "Inbox"]

\* Healthy polling can continue indefinitely while an Inbox item waits.
Poll ==
    /\ s.phase = "Inbox"
    /\ s' = [s EXCEPT !.pulse = ~@]

Claim ==
    /\ s.phase = "Queued" /\ Recoverable
    /\ s' = [s EXCEPT !.phase = "Claimed", !.candidates = @ - 1, !.attempts = @ + 1]

\* Evidence collection can outlive the claim. Only the worker can send it.
Dispatch ==
    /\ s.phase = "Claimed" /\ s.current /\ s.enabled /\ s.eligible
    /\ s' = [s EXCEPT !.phase = "Verifying"]

\* A lost worker leaves a durable claim. A scan reports it after grace.
LoseWorker ==
    /\ s.phase \in {"Claimed", "Verifying"}
    /\ s' = [s EXCEPT !.phase = "Abandoned"]

Expire ==
    /\ s.phase = "Abandoned"
    /\ s' = [s EXCEPT !.phase = "Inbox"]

Verify ==
    /\ s.phase = "Verifying" /\ s.current /\ s.enabled /\ s.eligible
    /\ \/ s' = [s EXCEPT !.phase = "Authorized", !.supported = TRUE]
       \/ \E failure \in Failures :
           s' = [s EXCEPT !.phase = "Unavailable", !.failure = failure]

Resolve ==
    /\ s.phase = "Authorized" /\ s.current /\ s.enabled /\ s.supported
    /\ s' = [s EXCEPT !.phase = "Resolved"]

Invalidate ==
    /\ s.phase \in {"Unavailable", "Queued", "Claimed", "Verifying", "Authorized"}
    /\ \/ s' = [s EXCEPT !.current = FALSE, !.phase = "Superseded"]
       \/ s' = [s EXCEPT !.enabled = FALSE, !.phase = "Inbox"]
       \/ /\ s.phase # "Authorized"
          /\ s' = [s EXCEPT !.eligible = FALSE, !.phase = "Inbox"]

Next == Scan \/ Poll \/ Claim \/ Dispatch \/ Verify \/ Resolve \/ Invalidate \/ LoseWorker \/ Expire
Spec == Init /\ [][Next]_s /\ WF_s(Scan) /\ WF_s(Claim) /\ WF_s(Dispatch)
             /\ WF_s(Verify) /\ WF_s(Resolve) /\ WF_s(Expire)

NoSilentStall ==
    (s.phase \notin {"Inbox", "Resolved", "Superseded"}) ~>
    (s.phase \in {"Inbox", "Resolved", "Superseded"})

\* Notification alone cannot discharge this obligation.
AutomaticRecovery ==
    (s.phase = "Unavailable" /\ Recoverable) ~>
    (s.phase = "Claimed" \/ ~s.current \/ ~s.enabled \/ ~s.eligible \/ s.attempts = MaxRetries \/ s.candidates = 0)

ClaimProgress ==
    (s.phase = "Claimed") ~>
    (s.phase \in {"Verifying", "Abandoned"} \/ ~s.current \/ ~s.enabled \/ ~s.eligible)

Bounded == s.attempts <= MaxRetries
OneAdjustment ==
    [][s'.phase = "Claimed" => s'.attempts = s.attempts + 1 /\
       s'.candidates = s.candidates - 1]_s
SafeResolution == s.phase = "Resolved" => s.current /\ s.enabled /\ s.supported
=============================================================================
