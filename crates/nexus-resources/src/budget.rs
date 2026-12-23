//! A suggested job budget from the memory of this machine. It is for code that starts build jobs.
//!
//! The arithmetic is pure. It takes the limit and the memory in use from [`crate::cgroup`], and a per-job cost.
//! The caller gives the per-job cost, because the cost depends on the repository that builds.
//! [`PER_JOB_BYTES`] is a default for this repository only.
//! A job slot is one rustc job. The link step is the rustc job that builds a binary.
//! The formula does not cover the memory of the link step.
//!
//! The budget is read once, when [`read_max_jobs`] runs. It does not change after that.
//! Nothing is held for later memory growth.
//! If builds, the host, agents or browsers use more memory after the read, the budget can be too high.
//!
//! # Measurements
//!
//! All times are UTC.
//!
//! ## Spike
//!
//! A spike measured the values in this section. All its runs took place on 2026-12-19.
//! Both machines ran cargo 1.97.1 and rustc 1.97.1 (8bab26f4f 2026-07-14).
//!
//! - `wsl`: Ubuntu 26.04.1 on WSL2, kernel 6.18.58.1-microsoft-standard-WSL2, 12 CPUs, 8133562368 bytes of RAM.
//! - `docker-local`: a Debian 12 container on the same WSL2 host, 4 CPUs, 8133562368 bytes of RAM.
//!
//! Each build ran in a fresh scope without a memory limit, on an empty target directory.
//! The scope is a systemd scope on `wsl` and the container on `docker-local`.
//! A `RUSTC_WRAPPER` recorded the max RSS of every rustc call with `wait4`.
//! The per-job peak is the largest max RSS of a rustc call that does not build a binary.
//! The link peak is the largest max RSS of a rustc call that builds a binary.
//! `memory.peak` is the cgroup file of the scope, and it includes the page cache.
//! Anon is the largest `anon` value of the scope in `memory.stat`, sampled every 100 ms.
//!
//! The command `host` is `cargo build --locked --offline --profile host -p nexus-host`.
//! The command `test` is `cargo test --no-run --locked --offline -p nexus-host`.
//! The command `more` is `cargo test --no-run --locked --offline -p nexus-host -p nexus-workbench`.
//! The spike ran each one as `sh spike/run.sh calibrate` with `SPIKE_WORKLOAD` set to its name.
//!
//! | Machine | Start (run id) | Command | Per-job peak | Link peak | `memory.peak` | Anon |
//! |---|---|---|---|---|---|---|
//! | `wsl` | 02:04:24 | `host` | not recorded | not recorded | 4960919552 | not recorded |
//! | `wsl` | 02:12:59 | `host` | 3326742528 | 3481862144 | 5459562496 | 3489964032 |
//! | `docker-local` | 03:33:11 | `host` | 3297562624 | 3490271232 | 5714808832 | 3508420608 |
//! | `docker-local` | 04:40:39 | `test` | 3070025728 | 3146133504 | 7372525568 | 3257212928 |
//! | `docker-local` | 04:43:31 | `more` | 2948243456 | 4061126656 | 7575244800 | 5722562560 |
//!
//! The idle reading is the median of 10 samples of `MemTotal` minus `MemAvailable`.
//! The samples are 1 s apart, and the spike took them before any build, with `sh spike/run.sh env`.
//!
//! | Machine | Start | Idle reading | `MemAvailable` at idle |
//! |---|---|---|---|
//! | `wsl` | 02:12:01 | 969117696 | 7164444672 |
//! | `docker-local` | 03:32:32 | 1093480448 | 7040081920 |
//!
//! [`PER_JOB_BYTES`] is the per-job peak of the `wsl` run that started at 02:12:59.
//! It is the larger value of the two machines.
//! The budget does not use the idle readings. It reads the memory in use.
//!
//! ## Idle use of a test container
//!
//! This is a local test container, not a cloud machine. It ran only the shell that took the samples.
//! Machine `docker-local`: a `debian:bookworm` container on the same WSL2 host, under Docker Engine 29.10.2.
//! It had 4 CPUs, a memory limit of 7059820544 bytes and no swap.
//! It started on 2026-12-23 at 20:24:02 and took 10 samples, 1 s apart, with this command:
//!
//! ```sh
//! docker run --rm --cpus=4 --cpuset-cpus=0-3 \
//!   --memory=7059820544 --memory-swap=7059820544 debian:bookworm sh -c '
//! for i in 1 2 3 4 5 6 7 8 9 10; do
//!   cur=$(cat /sys/fs/cgroup/memory.current)
//!   inactive=$(awk "\$1 == \"inactive_file\" {print \$2}" /sys/fs/cgroup/memory.stat)
//!   avail=$(awk "\$1 == \"MemAvailable:\" {printf \"%.0f\", \$2 * 1024}" /proc/meminfo)
//!   echo "in_use=$((cur - inactive)) current=$cur inactive_file=$inactive mem_available=$avail"
//!   sleep 1
//! done'
//! ```
//!
//! | Value | Lowest | Median | Highest |
//! |---|---|---|---|
//! | `memory.current` minus `inactive_file` | 1982464 | 2349056 | 2625536 |
//! | `inactive_file` | 0 | 0 | 0 |
//! | `MemAvailable` | 6332891136 | 6334943232 | 6346141696 |
//!
//! The budget of this container, with [`PER_JOB_BYTES`] and the median values:
//!
//! - Old, with a fixed idle reserve of 1093480448 bytes: 1 job (1.79 before the floor).
//! - New, with the memory in use: 1 job (1.90 before the floor).
//!
//! The limit and the use alone allow 2 jobs (2.12). `MemAvailable` caps the room, so the budget stays at 1.
//! A budget of 2 jobs needs 6653485056 bytes of `MemAvailable`.
//!
//! # What nobody measured
//!
//! - A cloud machine. Every value comes from one local host.
//! - The memory of one agent. On `wsl`, Claude Code 2.1.352 did not start (exit 1). On `docker-local`, no agent ran.
//! - The marginal cost of one more job. The per-job peak is an upper bound for one call, not a marginal cost.
//! - The revision of the source tree that the builds used. The spike files do not record it.
//!
//! The raw CSV files of the spike are not in this repository.

use std::num::{NonZeroU32, NonZeroU64};

/// The default memory cost of one build job, for builds of this repository only: `nexus-host` and `nexus-workbench`.
///
/// It is an upper bound: the max RSS of one rustc job outside the link step. See the module doc for the runs.
/// It is not a typical cost and not a marginal cost.
/// Do not lower it without a measurement of the marginal cost of one extra job.
/// A caller that builds another repository passes its own cost to [`read_max_jobs`].
///
/// The link step is a separate memory peak that the formula does not cover.
/// On `docker-local`, the link step of the `host` build peaked about 5% higher.
/// On a build of two crates (`more`), it peaked about 22% higher.
pub const PER_JOB_BYTES: NonZeroU64 = NonZeroU64::new(3_326_742_528).expect("a per-job cost above zero");

/// A suggested job budget: floor((`limit` - `in_use`) / `per_job`), at least 1 and at most `cpus`.
///
/// It is a target for a scheduler. Nothing enforces it as a limit.
/// The minimum is 1, also when `in_use` is larger than `limit`.
/// Each separate Cargo run has one job slot of its own, so more jobs than this can run at the same time.
pub fn max_jobs(limit: u64, in_use: u64, per_job: NonZeroU64, cpus: NonZeroU32) -> u32 {
    let fit = limit.saturating_sub(in_use) / per_job;
    u32::try_from(fit).unwrap_or(u32::MAX).clamp(1, cpus.get())
}

/// The suggested job budget of this machine, from its memory limit, its memory in use and its CPU count.
/// It reads them at the time of the call.
/// `per_job` is the memory cost of one job of the build that the caller runs. Use [`PER_JOB_BYTES`] for this repository.
/// None means that the memory or the CPU count is unknown. The caller then does not guess a job count.
///
/// The CPU count takes the affinity mask and the cgroup CPU quota into account, per the std 1.97.0 docs.
/// It can overcount when those cannot be read, and the memory term still applies then.
#[cfg(target_os = "linux")]
pub fn read_max_jobs(per_job: NonZeroU64) -> Option<u32> {
    let memory = crate::cgroup::read_memory_use()?;
    let cpus = std::thread::available_parallelism().ok()?;
    let cpus = NonZeroU32::try_from(cpus).unwrap_or(NonZeroU32::MAX);
    Some(max_jobs(memory.limit, memory.in_use, per_job, cpus))
}

/// The suggested job budget. None: only Linux has cgroup files to read.
#[cfg(not(target_os = "linux"))]
pub fn read_max_jobs(_per_job: NonZeroU64) -> Option<u32> {
    None
}

#[cfg(test)]
#[path = "budget_tests.rs"]
mod tests;
