# Build-pool spike: cloud runbook

This runbook is for the person who runs the build-pool spike on a Nexus cloud machine.
The run takes about 2 hours. Follow the steps in order.
Stop at any exit code that the safety rules name.

## Get the code

1. Clone the fork with `git clone https://github.com/jvmacedos/nexus.git`, then enter the folder.
2. Switch to the spike branch with `git switch spike/build-pool`.
3. Check the tools: `cargo -V`, `python3 -V`, `df -h ~` and `claude --version`.

The env stage starts Claude Code once, with a one-line prompt and no tools. It samples the agent reserve.
It needs Claude Code signed in. When it is not, the stage records `unverified` and goes on.

## Start the session clock

Run this first in the session. The heavy stage reads the value to learn how much of the 2 hours is left.

```sh
export SPIKE_SESSION_START=$(date +%s)
```

## Run the stages

Set the label and the winning variable. The local results name `CARGO_MAKEFLAGS` as the winner.
List `confirm` last, so that the cloud rows record the winner.

```sh
export SPIKE_LABEL=cloud
winner=CARGO_MAKEFLAGS
sh spike/run.sh env
sh spike/run.sh calibrate
sh spike/run.sh protocol --cases baseline,join,empty,tokens1,flags,kill9,proofs,signal,pool,confirm --vars "$winner"
SPIKE_VAR="$winner" SPIKE_PROTO_DIR=spike/results/cloud sh spike/run.sh heavy --sequence
```

Each stage writes its own files to `spike/results/cloud`. A stage can run alone.

## What `heavy --sequence` does

It runs one session of arms in a fixed order:

1. none, run 1.
2. sched.
3. static.
4. none, run 2.
5. none, run 3.
6. mismatch and five.

Each run starts only if its estimate fits in the time left. A run that does not fit becomes a `gap` row in `arms.csv`.
A gap row is not a pass and not a fail.

The cloud run counts are: none runs 3 times, static and sched run once each. A gap row shows a skipped run.
Every arm except mismatch runs in its own scope with `MemoryMax` set to MemTotal minus 1 GiB and no swap.
The mismatch arm runs one build alone, with no limit.

## The workload ladder

When the none arm does not reach the limit in time, run it with `--arm none --ladder`.
The stage then runs the `test` workload, then the `more` workload.
A Docker container allows one scoped run. There, run each step in a new container with
`SPIKE_WORKLOAD=test` or `more` and `--arm none --ladder --ladder-step N`.
If step 2 also misses, the stage exits with code 6. A lower limit is the person's decision.

## Time budget

The heavy stage refuses to start when one calibration build took more than 700 s. It exits with code 4.
Check a calibration from another machine before the cloud run:

```sh
sh -c '. spike/lib/fit.sh; spike_fit_precheck spike/results/wsl/calibrate.csv host'
```

To resume in a new session, run the same stage with the same `SPIKE_LABEL`. Set a new `SPIKE_SESSION_START` first.
The results folder is reused, and `arms.csv` keeps its earlier rows.

## Safety rules

- Never set `SPIKE_LIMIT_BYTES` above the default. The default is MemTotal minus 1 GiB.
- Exit 6 means ask before you go on. A lower limit or a ladder step needs the person's decision.
- Exit 2 means the scope launcher has no memory controller. Record the gap and stop.
- Exit 5 means a scope payload lost its variables. Stop and report it.
- Exit 7 means the idle reserve is above 1 GiB. A kill may land outside the scope. Stop and report it.
- Exit 1 from the sched arm means its variable does not match the cloud winner row.

## Bring the results back

Run the sensitive check first, before any commit of `spike/results/cloud`.
It must print `sensitive: OK`.

```sh
python3 -I spike/r24_check.py --sensitive spike/results/cloud
```

Then choose one way to return the results:

- Commit and push the files:

  ```sh
  git add spike/results/cloud
  git commit -s -m "spike: cloud results"
  git push fork spike/build-pool
  ```

- Print the summary and copy the output:

  ```sh
  sh spike/summary.sh spike/results/cloud
  ```
