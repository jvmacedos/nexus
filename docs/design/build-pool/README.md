# The build pool model

This note is for maintainers who review the design of the build pool.
It is also for people who run the model check.
It explains the TLA+ model of the slot pool in this directory, and how to check it.

The pool lends slots from one machine-wide pool to each client through the client's own fifo.
A child is an agent run or a terminal command, not one build.
The #1711 comment calls it a client.

The pool design bounds slots to a measured budget plus one floor slot per client.
`Safety` checks `Out <= ceiling`, where `Out` counts pool slots only.
The ceiling follows `Capacity`, which is the budget minus the live children, or 0.
Floor slots are outside the pool. The model assumes one per live child and does not check it.
So the total is pool slots plus floor slots. With more live children than budget, the floor slots alone exceed it.
A budget drop revokes nothing, so the slots lent drain to the pool capacity as they come back.
So after a drop, the bound holds only in the end.
Slots stranded by quarantine do not come back, so the bound does not cover them.
The floor slot is not part of the checked model.
TLC checks the pool part with `Safety`, `Convergence` and the `OverBudget` run.

A link step sits outside the slot model, so the claim covers slots, not memory.
TLC checks the model on two children and three slots, and each broken variant fails.

## Run the check

```sh
docs/design/build-pool/check.sh
```

Run it from the repository root.
It needs Java 11 or newer.
The author tested it with OpenJDK version 25.0.5.1.
The first run downloads TLA+ tools 1.7.4 (TLC 2.19) into the user cache and checks its SHA-256.
The author recorded the pinned hash at the first download of the official release.
GitHub shows no digest for the file.
Later runs reuse the file.
The script pins 1.7.4.
The run takes about 11 s on a WSL2 machine, with the file cached.
The last line reads `check.sh: 8 of 8 runs as expected`.
The output shows how often each action ran and the number of distinct states.
No CI job runs this check.
The deadlock check stays on.

## Words

A slot is one byte in a client's fifo, and it lets one job run.
The host cannot see one `cargo` exit inside a live agent, so the lease ends when the child ends.
The model assumes every live client runs one job on its own implicit slot, the floor slot.
The model does not store the floor slot.
The #1711 spike measured this once, with Cargo 1.97.1: with an empty pool, Cargo still runs one job.
Read it as a lower bound on running jobs.

The pool capacity is the budget minus the live children, and never below 0.
When the note counts the slots of the pool, it counts the pool capacity.
It never counts the budget or the slots that exist.

A stranded slot is one the host lent to a child that died with a process still running.
That child's death proof can only time out, so quarantine keeps the slot for good.

The model is [`BuildPool.tla`](BuildPool.tla), and [`BuildPool.cfg`](BuildPool.cfg) sets the real run.
[`Trace.tla`](Trace.tla) and [`Trace.cfg`](Trace.cfg) replay one trace.
Each broken variant, and the `OverBudget` run, has its own `.cfg` file:

- [`NoReclaim.cfg`](NoReclaim.cfg)
- [`EarlyReclaim.cfg`](EarlyReclaim.cfg)
- [`LateRelease.cfg`](LateRelease.cfg)
- [`IgnoreBudget.cfg`](IgnoreBudget.cfg)
- [`UnfairRelease.cfg`](UnfairRelease.cfg)
- [`OverBudget.cfg`](OverBudget.cfg)

## Actions

The model has 12 actions.
The table lists who takes each one, what the host reads and its fairness.

| Action | Who | Plain words | Host reads | Fairness |
| --- | --- | --- | --- | --- |
| `Start` | environment | A child arrives. Capacity drops by one. | the new child process | none |
| `Request` | client | A job wants one more slot. | nothing | none |
| `Lend` | host | Put one byte in the fifo of the next empty live child, in turn. | `free`, `lent`, the capacity, the fifo, live status, the turn | weak, as the lender |
| `Acquire` | client | A waiting job reads the byte. | nothing | strong |
| `Release` | client | A job writes its byte back. | nothing | weak |
| `Trim` | host | Take one unused byte back from a live child. | whether the fifo holds a byte, live status | strong |
| `Die` | environment | The child exits. | the exit | none |
| `Reclaim` | host | The death proof passed. Credit every slot it lent. | the proof result, `lent` | weak |
| `Quarantine` | host | The death proof timed out. Credit nothing. | the proof timeout | none |
| `LateRelease` | stray process | A byte arrives after the reclaim. The host ignores it. | nothing | none |
| `BudgetDown` | host | The budget moves down by one. Nothing is revoked. | its own budget | none |
| `BudgetUp` | host | The budget moves up by one. | its own budget | none |

`Request`, `Acquire` and `Release` are client steps.
The host never sees them.
It sees only bytes in a fifo.
`Request` only marks a job as waiting, so the model has waiting jobs to check.

`Die` has two outcomes.
In one, no process stays, so the death proof passes.
In the other, one process stays, so the proof times out.

## What the host can see

The host sees its own fields, the fifos and the child processes.
It does not see what a job does inside a child.

| State | Host sees it | How |
| --- | --- | --- |
| `budget`, `free`, `lent` and `turn` | yes | its own fields |
| `idle` | yes | `poll` on the fifo, empty or not |
| `held` | no | a slot held by a job is not in the fifo |
| `waiting` | no | a job blocked in `read` is invisible |
| live status | yes | the child process |
| the death proof result | only after the proof | the proof passes, or it times out |
| time | yes in the code, no in the model | the host has a clock, and the model has none |
| `ceiling` | no | the code has no such field |

`Lend` and `Trim` read only what the host sees.
A job blocked in `read` is invisible to the host.
The ghost ceiling is a proof variable: no action reads it, and the code has no such field.

## Properties

Each item says what TLC checks, in plain words.

`Safety`: no step raises the slots out, in fifos or held, above the pool capacity.
A ghost ceiling in the spec states this: it rises only with capacity and falls as slots come back.
So a budget drop or a new child never makes a lend unsafe.
A drop revokes nothing, so the slots out can stay above the new capacity for a while.
`Safety` sets no bound on them then, and `Convergence` covers that case.

`Conservation`: every slot is in one of four places.
It is free in the host, or idle in a live child's fifo.
It is held by a live child's job, or leaked to a child that is no longer live.
The four counts always add up to `MaxJobs`, the largest budget.

`NoLeakAfterReclaim` and `EveryDeathReclaimed` cover the leak after a death.
A reclaimed child holds no slot in any state.
A child whose death proof passes gets every lent slot credited back in the end.
A quarantined child's slots are never credited.
So the claim covers only a child that passes the proof.

`Convergence`: after a drop, the slots lent fall in the end.
They fall to the larger of the pool capacity and the stranded slots.
The check compares `TotalLent`, the slots lent, with `Capacity`, the pool capacity.
The `OverBudget` run shows that a state above capacity is reachable, so `Convergence` has a state to check.

`Liveness`: every waiting child gets a slot in the end, unless it exits first.
This holds only under the fairness assumptions below and one premise about capacity.
The premise is this sentence:
From some point on, the pool capacity stays larger than the number of slots that quarantine has stranded.
In the spec, it reads `<>[](Capacity > Stranded)`.
The premise compares the stranded slots with the pool capacity, not with the budget.

A count of the slots that exist would mislead here.
Take a budget of 3, one stuck child that was lent 2 slots, and one live child.
One of the 3 slots is not stranded.
Yet capacity is 2, the stranded slots are 2, and the premise fails.

The deadlock check cannot fire, because a budget step is always possible.
So the liveness property, not the deadlock check, shows progress.

### The design checks and the TLC checks

This note checks four properties and one invariant.
The four properties are safety, no leak after reclaim, convergence and liveness.
The invariant is conservation.
TLC sorts checks by their form, not by these names.
A check that must hold in every state goes on the `INVARIANTS` line.
A check about whole behaviors goes on the `PROPERTIES` line.
So `BuildPool.cfg` lists four invariants and three temporal properties.

| Design check | TLC check | Kind |
| --- | --- | --- |
| safety | `Safety` | invariant |
| no leak after reclaim | `NoLeakAfterReclaim`, `EveryDeathReclaimed` | invariant, temporal property |
| convergence | `Convergence` | temporal property |
| liveness | `Liveness` | temporal property |
| conservation | `Conservation` | invariant |

Every state must meet safety, so TLC checks it as an invariant.
No leak after reclaim has two parts.
A reclaimed child holds no slot in any state.
A child whose death proof passes is reclaimed in the end.
`TypeOK` is the fourth invariant, but it is not a design check.
It only checks that each variable holds a value of the right kind.

## Fairness

Fairness is an assumption about which steps the world runs.
Weak fairness means that a step which can run all the time runs in the end.
Strong fairness means that a step which can run again and again runs in the end.

The model makes six assumptions:

- Weak, the lender: it lends in the end when it can.
- Weak, `Release`: a job that holds a slot returns it in the end, so every job finishes.
- Weak, `Reclaim`: a child whose death proof passed is reclaimed in the end.
- Strong, `Acquire`: a waiting job that is offered a slot again and again takes it in the end.
- Strong, `Trim`: a slot that keeps coming back unused is trimmed in the end.
- The premise: from some point on, capacity stays above the slots that quarantine has stranded.

Weak fairness alone is not enough.
The host cannot tell a waiting job from an idle child, because both leave an unused slot in the fifo.
`Trim` must take that slot, or an idle child keeps it.
A waiting job then sees the slot come and go.
A child can also release and take the same slot again and again.
So the slot is unused only now and then.
A step that can run only now and then escapes weak fairness, and strong fairness closes that gap.

The round-robin turn reaches a child that wants nothing.
That child gets one slot.
Its fifo is then not empty, so the turn moves on.
The host may wait before it trims.
The model allows any wait.
`Safety` holds for any wait.

Fairness does not change which states TLC reaches, so `Safety` and the other invariants need no fairness.
`Liveness` needs all six assumptions.
Make a strong one weak, or drop any other, and TLC finds a waiting child that never gets a slot.
`Convergence` needs strong fairness on `Trim` and weak fairness on `Release` and `Reclaim`.
It still passes when `Acquire` has only weak fairness, or when the lender has no fairness.
`EveryDeathReclaimed` needs weak fairness on `Reclaim`.
The strong assumption on `Acquire` serves liveness only.

## Broken variants

Each variant breaks one rule, and TLC must find the break.

| File | Bug | Check that fails | TLC says |
| --- | --- | --- | --- |
| `NoReclaim.cfg` | no reclaim | `EveryDeathReclaimed` | `Temporal properties were violated.` |
| `EarlyReclaim.cfg` | reclaim while a holder lives | `Safety` | `Invariant Safety is violated.` |
| `LateRelease.cfg` | a late release after reclaim is credited | `Conservation` | `Invariant Conservation is violated.` |
| `IgnoreBudget.cfg` | lending ignores the budget | `Safety` | `Invariant Safety is violated.` |
| `UnfairRelease.cfg` | a job may keep its slot forever | `Liveness` | `Temporal properties were violated.` |
| `OverBudget.cfg` | no bug: shows that a state above capacity is reachable | `NeverOverBudget` | `Invariant NeverOverBudget is violated.` |

Each file names one check, so the failure names one broken rule.
No variant fails `Convergence` or `NoLeakAfterReclaim`.
So no run shows that these two checks can fail.
The script prints each counterexample.
In `EarlyReclaim`, the host reclaims a stuck child at once.
Then it lends a new child the slot that the stuck process still holds.

## A short trace

`Trace.tla` replays these steps through the real actions, and the script checks the replay on every run.
The `Trace` run ends on purpose with `TraceUnfinished` violated, so TLC prints the steps of the trace.
The run has a budget of 3 and two children.

| Step | Action | free | lent | idle | held | waiting | Capacity |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0 | initial | 3 | 0, 0 | 0, 0 | 0, 0 | no, no | 3 |
| 1 | `Start(1)` | 3 | 0, 0 | 0, 0 | 0, 0 | no, no | 2 |
| 2 | `Start(2)` | 3 | 0, 0 | 0, 0 | 0, 0 | no, no | 1 |
| 3 | `Request(1)` | 3 | 0, 0 | 0, 0 | 0, 0 | yes, no | 1 |
| 4 | `Lend(1)` | 2 | 1, 0 | 1, 0 | 0, 0 | yes, no | 1 |
| 5 | `Acquire(1)` | 2 | 1, 0 | 0, 0 | 1, 0 | no, no | 1 |
| 6 | `Request(2)` | 2 | 1, 0 | 0, 0 | 1, 0 | no, yes | 1 |
| 7 | `Die(1)` | 2 | 1, 0 | 0, 0 | 1, 0 | no, yes | 2 |
| 8 | `Reclaim(1)` | 3 | 0, 0 | 0, 0 | 0, 0 | no, yes | 2 |
| 9 | `Lend(2)` | 2 | 0, 1 | 0, 1 | 0, 0 | no, yes | 2 |
| 10 | `Acquire(2)` | 2 | 0, 1 | 0, 0 | 0, 1 | no, no | 2 |

The column `free` starts at 3 because it counts slots not lent, while capacity limits lending.
With both children live, capacity is 1.
One slot is lent already, so child 2 waits at step 6 and no lend is possible.
After `Die(1)`, the dead child's floor slot is gone, so capacity rises to 2.
`Lend(2)` can run before `Reclaim(1)`.
The trace runs `Reclaim(1)` first, but `Trace.tla` also checks that `Lend(2)` is possible right after `Die(1)`.
`Reclaim` returns the slot the dead child had.
Without it, that slot is lost for good.
A capacity of one slot holds only while both children live.

## Abstractions

| Model | Real system | What is lost |
| --- | --- | --- |
| A child | An agent run or a terminal command | One `cargo` that dies inside a live agent |
| A slot | One byte in a fifo | Memory bytes and link-step peaks |
| `free` out of `MaxJobs` | The host counter, where capacity limits how many are out | The code may compute spare room as capacity minus `lent` |
| The step `idle[c] - 1` in `Trim` | A non-blocking read of one byte | A byte goes to the host or to a client, never both, so an atomic step is fair |
| `gone` and `stuck` | The result of the death proof | The model trusts the proof |
| `LateRelease` | A write into an unlinked fifo | Kept to show that the host must not count it |
| Fairness | Scheduling and timing | No clock and no tick length |
| `ceiling` | Nothing | A proof variable |

## What the model does not cover

- host restart
- the cross-run `setsid` leftover
- a lending cap per child, because the pool design has none
- fifo creation failure, where the pool fails open
- memory bytes and link-step peaks, because a slot is not memory
- time and tick lengths
- the floor job of a quarantined child: it may still run one job, and capacity does not count it

## The demo numbers

With three clients, capacity is 0 for any budget of 3 or less.
The #1711 spike ran three parallel builds of `nexus-host`.
There, one heavy unit, such as the 3.30 GB largest rustc job, may set the peak.
With a floor slot per client, the 5.97 GB budget cannot cover three such units, which need 9.89 GB.
PR 1 sets the budget to `floor((limit - reserve) / per_job)`, and never below 1 job.
At the spike limit that is 1 job, so capacity is `max(0, 1 - 3)`, which is 0.
Three live children exceed a budget of 1 or 2 jobs, so capacity is 0.
So the liveness promise says nothing there, because its premise fails.
The model does not check that these builds move on their floor slots.

The numbers about the spike come from the [posted #1711 comment](https://github.com/nexus-xyz/nexus/issues/1711#issuecomment-7866587918).
