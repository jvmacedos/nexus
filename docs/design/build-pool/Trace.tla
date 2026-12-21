---- MODULE Trace ----
\* This module replays the trace of the design note through the real actions of BuildPool.
EXTENDS BuildPool

VARIABLES i, action

TInit == Init /\ i = 0 /\ action = "initial"

Step(n, name, A) == i = n /\ A /\ i' = n + 1 /\ action' = name

TNext ==
    \/ Step(0, "Start(1)", Start(1))
    \/ Step(1, "Start(2)", Start(2))
    \/ Step(2, "Request(1)", Request(1))
    \/ Step(3, "Lend(1)", Lend(1))
    \/ Step(4, "Acquire(1)", Acquire(1))
    \/ Step(5, "Request(2)", Request(2))
    \/ Step(6, "Die(1)", Die(1) /\ status'[1] = "gone")
    \/ Step(7, "Reclaim(1)", Reclaim(1))
    \/ Step(8, "Lend(2)", Lend(2))
    \/ Step(9, "Acquire(2)", Acquire(2))

TSpec == TInit /\ [][TNext]_<<vars, i, action>>

\* This check is meant to fail. The counterexample is the whole trace.
TraceUnfinished == i < 10

\* After the child dies, the capacity rises, so Lend(2) can run before the reclaim.
\* It cannot run before the death.
NoLendBeforeDeath == i = 6 => ~ENABLED Lend(2)
LendBeforeReclaim == i = 7 => ENABLED Lend(2)
====
