#!/usr/bin/env python3
"""D-24 verdict of the build-pool spike: three triggers and one fallback line.

    python3 -I spike/verdict.py [--out FILE] DIR...

It reads protocol.csv, proofs.csv and agent_env.csv from each DIR and skips the absent ones (it lists them). Each
trigger is `fired`, `clear` or `untested`:

  cargo_no_fifo    a winner row is `none`, or a join or pool row of the winning variable has a result other than
                   `pass`. An `untestable` row is not a failure of cargo: it makes the trigger `untested`.
  agent_drops_var  a verified agent whose env row says seen_in_shell=no is `untested` until a carry row exists,
                   fixed when a carry row says yes, and failed when every carry row says no. The trigger fires
                   when an agent failed. A fallback verdict on this trigger therefore rests on a failed carry
                   attempt. With no verified agent at all it is `untested`.
  no_safe_proof    no death proof is correct in every case that was testable, across all DIRs.

The empty-pool check is printed as `info empty_pool_one_job` and is not a trigger.

Output: one `trigger NAME: STATE (evidence)` line per trigger, the info line and `fallback: yes|no|untested`. With
--out, the same lines go to FILE as CSV. Exit 2 when no DIR holds a protocol.csv, else 0.
"""

import csv
import os
import sys

TRIGGERS = ("cargo_no_fifo", "agent_drops_var", "no_safe_proof")


def label(directory):
    """The last path part: evidence never carries a full path."""
    return os.path.basename(os.path.normpath(directory)) or directory


def read_rows(directory, name, absent):
    """Rows of DIR/NAME as dicts, or None when the file is absent (then it is listed)."""
    path = os.path.join(directory, name)
    if not os.path.isfile(path):
        absent.append("%s/%s" % (label(directory), name))
        return None
    with open(path, newline="") as handle:
        return list(csv.DictReader(handle))


def cargo_no_fifo(protocol):
    failures = []
    passed = 0
    untestable = 0
    winners = []
    for name, rows in protocol:
        winner = next((r for r in rows if r["scenario"] == "winner"), None)
        if winner is None:
            continue
        var = winner["var"]
        winners.append("%s=%s" % (name, var))
        if var == "none":
            failures.append("%s: winner is none" % name)
            continue
        for row in rows:
            if row["scenario"] in ("join", "pool") and row["var"] == var:
                if row["result"] == "pass":
                    passed += 1
                elif row["result"] == "untestable":
                    untestable += 1
                else:
                    failures.append("%s: %s %s is %s" % (name, row["scenario"], var, row["result"]))
    if failures:
        return "fired", "; ".join(failures)
    evidence = "winner %s; join and pool rows passed %d, untestable %d" % (", ".join(winners) or "absent", passed, untestable)
    if not winners or passed == 0 or untestable:
        return "untested", evidence
    return "clear", evidence


def agent_drops_var(agent_rows):
    """agent_rows: list of (dir label, rows). Returns state, evidence and the per-agent lines."""
    verdicts = []
    listed = []
    failed = untested = verified = 0
    for name, rows in agent_rows:
        agents = []
        for row in rows:
            if row["agent"] not in agents:
                agents.append(row["agent"])
        for agent in agents:
            env = [r for r in rows if r["agent"] == agent and r["mode"] == "env"]
            carry = [r for r in rows if r["agent"] == agent and r["mode"] == "carry"]
            if not env:
                continue
            env_row = env[-1]
            if env_row["verified"] != "yes":
                note = env_row["notes"].split(";")[0].strip()
                if note.startswith("unverified:"):
                    note = note[len("unverified:") :].strip()
                listed.append("%s unverified (%s)" % (agent, note or "no note"))
                continue
            verified += 1
            if env_row["seen_in_shell"] == "yes":
                verdicts.append("%s: shell sees the variable" % agent)
            elif env_row["seen_in_shell"] != "no":
                untested += 1
                verdicts.append("%s: env row has no answer" % agent)
            else:
                answers = [(r["method"], r["seen_in_shell"]) for r in carry if r["seen_in_shell"] in ("yes", "no")]
                fixed = [m for m, s in answers if s == "yes"]
                if fixed:
                    verdicts.append("%s: shell drops it, fixed by %s" % (agent, ", ".join(fixed)))
                elif answers:
                    failed += 1
                    verdicts.append("%s: shell drops it, no carry method works (tried %s)" % (agent, ", ".join(m for m, _ in answers)))
                else:
                    untested += 1
                    verdicts.append("%s: shell drops it, no carry method tried yet" % agent)
    evidence = "; ".join(verdicts + listed) or "no agent_env rows"
    if failed:
        return "fired", evidence
    if untested or verified == 0:
        return "untested", evidence
    return "clear", evidence


def no_safe_proof(proofs):
    tested = {}
    wrong = {}
    for _, rows in proofs:
        for row in rows:
            if row["verdict"] == "untestable" or row["correct"] not in ("yes", "no"):
                continue
            tested[row["proof"]] = tested.get(row["proof"], 0) + 1
            if row["correct"] == "no":
                wrong[row["proof"]] = wrong.get(row["proof"], 0) + 1
    if not proofs:
        return "untested", "no proofs.csv"
    safe = sorted(p for p in tested if p not in wrong)
    unsafe = sorted(wrong)
    evidence = "safe: %s; wrong in some case: %s" % (", ".join(safe) or "none", ", ".join(unsafe) or "none")
    return ("clear" if safe else "fired"), evidence


def empty_pool(protocol):
    rows = [r for _, rs in protocol for r in rs if r["scenario"] == "empty"]
    if not rows:
        return "na", "no empty rows"
    ok = all(r["result"] == "pass" and r["max_overlap"] == "1" for r in rows)
    return ("yes" if ok else "no"), "%d empty rows, %d with overlap 1 and pass" % (
        len(rows),
        sum(1 for r in rows if r["result"] == "pass" and r["max_overlap"] == "1"),
    )


def main(argv):
    out = None
    dirs = []
    args = list(argv)
    while args:
        arg = args.pop(0)
        if arg == "--out":
            if not args:
                print("verdict: --out needs a file", file=sys.stderr)
                return 1
            out = args.pop(0)
        else:
            dirs.append(arg)
    if not dirs:
        print("usage: python3 -I spike/verdict.py [--out FILE] DIR...", file=sys.stderr)
        return 1

    absent = []
    protocol, proofs, agents = [], [], []
    for directory in dirs:
        for name, bucket in (("protocol.csv", protocol), ("proofs.csv", proofs), ("agent_env.csv", agents)):
            rows = read_rows(directory, name, absent)
            if rows is not None:
                bucket.append((label(directory), rows))
    if not protocol:
        for item in absent:
            print("note absent: %s" % item)
        print("verdict: no DIR holds a protocol.csv", file=sys.stderr)
        return 2

    states = {
        "cargo_no_fifo": cargo_no_fifo(protocol),
        "agent_drops_var": agent_drops_var(agents),
        "no_safe_proof": no_safe_proof(proofs),
    }
    empty_state, empty_evidence = empty_pool(protocol)
    if any(state == "fired" for state, _ in states.values()):
        fallback = "yes"
    elif any(state == "untested" for state, _ in states.values()):
        fallback = "untested"
    else:
        fallback = "no"
    summary = ", ".join("%s %s" % (n, states[n][0]) for n in TRIGGERS)

    lines = []
    csv_rows = [("kind", "name", "state", "evidence")]
    for item in absent:
        lines.append("note absent: %s" % item)
        csv_rows.append(("note", "absent", "absent", item))
    for name in TRIGGERS:
        state, evidence = states[name]
        lines.append("trigger %s: %s (%s)" % (name, state, evidence))
        csv_rows.append(("trigger", name, state, evidence))
    lines.append("info empty_pool_one_job: %s" % empty_state)
    csv_rows.append(("info", "empty_pool_one_job", empty_state, empty_evidence))
    lines.append("fallback: %s" % fallback)
    csv_rows.append(("fallback", "verdict", fallback, summary))

    print("\n".join(lines))
    if out:
        with open(out, "w", newline="") as handle:
            writer = csv.writer(handle, lineterminator="\n")
            for row in csv_rows:
                writer.writerow([cell.replace(",", ";") for cell in row])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
