"""PSI and anon-headroom lead time before the first OOM kill, and the ceilings of a passing run.

usage: python3 -I psi_lead.py LIMIT_BYTES failing.csv [passing.csv]

The CSV files are the output of sampler.sh. Columns:
t_up,current,anon,file,peak,oom_kill,psi_some10,psi_some_total,psi_full10,psi_full_total,sys_some10

For a failing trace it prints, for each PSI and anon level, how many seconds before the first kill the level was
reached, and one line `PSI moves before the kill: yes|no`. `yes` means psi_some10 >= 1 or psi_some_total > 0
at a time before the first oom_kill > 0. It prints `no oom_kill in FILE` and exits 0 when the trace has no kill.
It exits 2 when a file is missing. Standard library only.
"""

import csv
import sys

PSI_LEVELS = [1, 5, 10, 20, 40]
HEADROOM_LEVELS = [0.70, 0.80, 0.85, 0.90, 0.95]


def rows(path):
    with open(path, newline="") as handle:
        for row in csv.DictReader(handle):
            yield {
                "t": float(row["t_up"]),
                "anon": int(row["anon"] or 0),
                "oom": int(row["oom_kill"] or 0),
                "some10": float(row["psi_some10"] or 0),
                "some_total": int(row["psi_some_total"] or 0),
            }


def lead(before, kill, test):
    hit = next((r["t"] for r in before if test(r)), None)
    return "never before the kill" if hit is None else f"lead {kill - hit:.1f} s"


def failing(limit, path):
    data = list(rows(path))
    kill = next((r["t"] for r in data if r["oom"] > 0), None)
    if kill is None:
        print("no oom_kill in", path)
        return
    print(f"first oom_kill at t={kill:.2f}")
    before = [r for r in data if r["t"] < kill]
    for level in PSI_LEVELS:
        print(f"some avg10 >= {level:>2}: " + lead(before, kill, lambda r: r["some10"] >= level))
    print("some total > 0: " + lead(before, kill, lambda r: r["some_total"] > 0))
    for level in HEADROOM_LEVELS:
        print(f"anon >= {level:.0%} of limit: " + lead(before, kill, lambda r: r["anon"] >= level * limit))
    print(f"max anon before the kill: {max((r['anon'] for r in before), default=0) / 2**20:.0f} MiB")
    moved = any(r["some10"] >= 1 or r["some_total"] > 0 for r in before)
    print("PSI moves before the kill: " + ("yes" if moved else "no"))


def passing(limit, path):
    data = list(rows(path))
    top = max(r["anon"] for r in data)
    print(f"passing run: max some avg10 = {max(r['some10'] for r in data):.2f}, "
          f"max anon = {top / 2**20:.0f} MiB ({top / limit:.0%} of limit), oom_kill at end = {data[-1]['oom']}")


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    limit = int(argv[1])
    for path in argv[2:]:
        try:
            open(path).close()
        except OSError as error:
            print(f"psi_lead: cannot read {path}: {error.strerror}", file=sys.stderr)
            return 2
    failing(limit, argv[2])
    if len(argv) > 3:
        passing(limit, argv[3])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
