---- MODULE BuildPool ----
\* This module models the slot pool of a Nexus host and the clients that use it.
\* The design note is README.md in this directory.
\* check.sh in this directory runs every check.
EXTENDS Naturals, FiniteSets

CONSTANTS Children,   \* 1..n, so that the round-robin order exists
          MaxJobs,    \* the largest budget, and the number of slots that exist
          Bug         \* "none", or the name of one injected bug

VARIABLES budget,   \* host: the current limit on slots out
          free,     \* host: slots not lent to any child
          lent,     \* host: its own count of slots lent to each child
          idle,     \* world: unused slots in each child fifo (the host can see them)
          held,     \* world: slots that processes of each child hold
          status,   \* world: new, live, gone, stuck, quarantined or reclaimed
          waiting,  \* world: a job of the child waits for a slot (the host cannot see it)
          turn,     \* host: the child where the round-robin starts
          ceiling   \* proof only: no action reads it

vars == <<budget, free, lent, idle, held, status, waiting, turn, ceiling>>

\* The turn arithmetic in Distance and Lend needs children numbered 1..n.
ASSUME Children = 1..Cardinality(Children)
ASSUME MaxJobs \in Nat
\* A mistyped variant name fails here, instead of passing as the real model.
ASSUME Bug \in {"none", "no_reclaim", "early_reclaim", "late_credit", "ignore_budget", "unfair_release"}

Max(a, b) == IF a > b THEN a ELSE b
Min(a, b) == IF a < b THEN a ELSE b

RECURSIVE Sum(_, _)
Sum(f, S) == IF S = {} THEN 0
             ELSE LET c == CHOOSE x \in S : TRUE IN f[c] + Sum(f, S \ {c})

With(S) == {c \in Children : status[c] \in S}
Live == With({"live"})

\* Capacity counts live children only. Each live child has one floor slot outside the pool.
Capacity == IF budget > Cardinality(Live) THEN budget - Cardinality(Live) ELSE 0
TotalLent == Sum(lent, Children)
Out == Sum(idle, Children) + Sum(held, Children)

\* Slots the host lent to a child that died with a process still running. The host never gets them back.
Stranded == Sum(lent, With({"stuck", "quarantined"}))
IdleSlots == Sum(idle, Live)
HeldSlots == Sum(held, Live)
LeakedSlots == Sum(idle, Children \ Live) + Sum(held, Children \ Live)

\* The proof bound follows the slots out down, and the capacity up. It never drives a step.
Ghost == ceiling' = Max(Capacity', Min(ceiling, Out'))

Init == /\ budget = MaxJobs
        /\ free = MaxJobs
        /\ lent = [c \in Children |-> 0]
        /\ idle = [c \in Children |-> 0]
        /\ held = [c \in Children |-> 0]
        /\ status = [c \in Children |-> "new"]
        /\ waiting = [c \in Children |-> FALSE]
        /\ turn = 1
        /\ ceiling = MaxJobs

\* A child arrives. Capacity drops by one.
Start(c) ==
    /\ status[c] = "new"
    /\ status' = [status EXCEPT ![c] = "live"]
    /\ UNCHANGED <<budget, free, lent, idle, held, waiting, turn>>
    /\ Ghost

\* A job of the child starts to wait for a slot.
\* This only marks the job as waiting, so the model has waiting jobs to check.
\* The host never sees it, so it models no host rule.
Request(c) ==
    /\ status[c] = "live" /\ ~waiting[c]
    /\ waiting' = [waiting EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<budget, free, lent, idle, held, status, turn>>
    /\ Ghost

\* A child can take a slot when it is live and its fifo is empty.
Eligible(c) == status[c] = "live" /\ idle[c] = 0
Distance(c) == (c + Cardinality(Children) - turn) % Cardinality(Children)

\* The host puts one slot in the fifo of the first eligible child, counting from the turn.
\* The turn then moves to the child after the one served.
\* The guard reads only what the host sees: its own count, the fifos and the turn.
Lend(c) ==
    /\ Eligible(c)
    /\ free > 0
    /\ Bug = "ignore_budget" \/ TotalLent < Capacity
    /\ \A d \in Children : Eligible(d) => Distance(c) <= Distance(d)
    /\ free' = free - 1
    /\ lent' = [lent EXCEPT ![c] = @ + 1]
    /\ idle' = [idle EXCEPT ![c] = @ + 1]
    /\ turn' = (c % Cardinality(Children)) + 1
    /\ UNCHANGED <<budget, held, status, waiting>>
    /\ Ghost

\* A waiting job takes a slot from the fifo of its child.
Acquire(c) ==
    /\ status[c] = "live" /\ waiting[c] /\ idle[c] > 0
    /\ idle' = [idle EXCEPT ![c] = @ - 1]
    /\ held' = [held EXCEPT ![c] = @ + 1]
    /\ waiting' = [waiting EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<budget, free, lent, status, turn>>
    /\ Ghost

\* A job puts its slot back in the fifo of its child.
Release(c) ==
    /\ status[c] = "live" /\ held[c] > 0
    /\ held' = [held EXCEPT ![c] = @ - 1]
    /\ idle' = [idle EXCEPT ![c] = @ + 1]
    /\ UNCHANGED <<budget, free, lent, status, waiting, turn>>
    /\ Ghost

\* The host takes back one unused slot from the fifo of a live child. There is no timer.
Trim(c) ==
    /\ status[c] = "live" /\ idle[c] > 0
    /\ idle' = [idle EXCEPT ![c] = @ - 1]
    /\ lent' = [lent EXCEPT ![c] = @ - 1]
    /\ free' = free + 1
    /\ UNCHANGED <<budget, held, status, waiting, turn>>
    /\ Ghost

\* A child exits. Either every process ends (gone) or one process stays (stuck).
Die(c) ==
    /\ status[c] = "live"
    /\ \E s \in {"gone", "stuck"} : status' = [status EXCEPT ![c] = s]
    /\ waiting' = [waiting EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<budget, free, lent, idle, held, turn>>
    /\ Ghost

\* The death proof passed. The host credits every slot it lent to the child.
Reclaim(c) ==
    /\ Bug # "no_reclaim"
    /\ status[c] = "gone" \/ (Bug = "early_reclaim" /\ status[c] = "stuck")
    /\ free' = free + lent[c]
    /\ lent' = [lent EXCEPT ![c] = 0]
    /\ idle' = [idle EXCEPT ![c] = 0]
    /\ held' = IF status[c] = "stuck" THEN held ELSE [held EXCEPT ![c] = 0]
    /\ status' = [status EXCEPT ![c] = "reclaimed"]
    /\ UNCHANGED <<budget, waiting, turn>>
    /\ Ghost

\* The death proof timed out. The host credits nothing.
Quarantine(c) ==
    /\ status[c] = "stuck"
    /\ status' = [status EXCEPT ![c] = "quarantined"]
    /\ UNCHANGED <<budget, free, lent, idle, held, waiting, turn>>
    /\ Ghost

\* A slot arrives after the reclaim. The fifo is gone, so the host ignores it.
LateRelease(c) ==
    /\ status[c] = "reclaimed"
    /\ free' = IF Bug = "late_credit" THEN free + 1 ELSE free
    /\ UNCHANGED <<budget, lent, idle, held, status, waiting, turn>>
    /\ Ghost

\* The budget moves down by one. No step takes back a slot that is already out.
BudgetDown ==
    /\ budget > 0
    /\ budget' = budget - 1
    /\ UNCHANGED <<free, lent, idle, held, status, waiting, turn>>
    /\ Ghost

\* The budget moves up by one.
BudgetUp ==
    /\ budget < MaxJobs
    /\ budget' = budget + 1
    /\ UNCHANGED <<free, lent, idle, held, status, waiting, turn>>
    /\ Ghost

Lender == \E c \in Children : Lend(c)

Next ==
    \/ BudgetDown
    \/ BudgetUp
    \/ \E c \in Children :
        \/ Start(c) \/ Request(c) \/ Lend(c) \/ Acquire(c) \/ Release(c) \/ Trim(c)
        \/ Die(c) \/ Reclaim(c) \/ Quarantine(c) \/ LateRelease(c)

\* Weak fairness: the lender, Release and Reclaim. Strong fairness: Acquire and Trim.
\* The variant with unfair Release drops the weak fairness on Release.
Fairness ==
    /\ WF_vars(Lender)
    /\ \A c \in Children :
        /\ Bug # "unfair_release" => WF_vars(Release(c))
        /\ WF_vars(Reclaim(c))
        /\ SF_vars(Acquire(c))
        /\ SF_vars(Trim(c))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ budget \in 0..MaxJobs
    /\ free \in 0..MaxJobs
    /\ lent \in [Children -> 0..MaxJobs]
    /\ idle \in [Children -> 0..MaxJobs]
    /\ held \in [Children -> 0..MaxJobs]
    /\ turn \in Children
    /\ ceiling \in 0..MaxJobs
    /\ status \in [Children -> {"new", "live", "gone", "stuck", "quarantined", "reclaimed"}]
    /\ waiting \in [Children -> BOOLEAN]

\* The slots out never exceed the proof bound.
Safety == Out <= ceiling

\* Every slot is free, idle, held, or leaked. A leaked slot belongs to a child that is not live.
Conservation == free + IdleSlots + HeldSlots + LeakedSlots = MaxJobs

\* A child that passed the death proof keeps nothing after the reclaim.
NoLeakAfterReclaim ==
    \A c \in Children :
        status[c] = "reclaimed" => lent[c] = 0 /\ idle[c] = 0 /\ held[c] = 0

\* This check is meant to fail. It shows that a budget drop can leave more slots held than the capacity.
NeverOverBudget == Sum(held, Children) <= Capacity

\* A child that passed the death proof gets all its slots back.
EveryDeathReclaimed == \A c \in Children : (status[c] = "gone") ~> (lent[c] = 0)

\* After a drop, the slots lent come down to the capacity. Stranded slots never come down.
Convergence == (TotalLent > Capacity) ~> (TotalLent <= Max(Capacity, Stranded))

\* Premise: from some point on, the pool capacity stays larger than the number of slots that quarantine has stranded.
\* Under that premise, every waiting job gets a slot in the end.
Liveness ==
    <>[](Capacity > Stranded) => \A c \in Children : waiting[c] ~> ~waiting[c]
====
