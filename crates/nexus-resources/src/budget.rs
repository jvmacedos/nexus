//! A suggested job budget from the memory of this machine.
//!
//! The arithmetic is pure. It takes the limit from [`crate::cgroup`], a reserve and a per-job cost.
//! A job slot is one rustc job. The link step is the rustc job that builds a binary.
//! The formula does not cover the memory of the link step.

use std::num::{NonZeroU32, NonZeroU64};

/// The memory cost of one build job: an upper bound from the peak RSS of one rustc job.
///
/// The value is the max RSS of one rustc job outside the link step.
/// It comes from one host build, measured on `wsl` on 2026-12-19.
/// It is the larger of the wsl and docker-local peaks. Outside the link step, the bound holds for both runs.
/// Local measurement, see the #1711 comment.
/// Not measured on a cloud machine.
///
/// It is not a typical cost and not a marginal cost.
/// Do not lower it without a measurement of the marginal cost of one extra job.
/// The link step is the rustc job that builds a binary.
/// On `docker-local`, the link step of the host build peaked at 3490271232 bytes, about 5% higher.
/// The same measure on a test build of two crates was 4061126656 bytes, about 22% higher.
/// The link step is a separate memory peak that this formula does not cover.
pub const PER_JOB_BYTES: NonZeroU64 = NonZeroU64::new(3_326_742_528).expect("a per-job cost above zero");

/// The memory kept for the host and the system while builds run: the idle host reserve.
///
/// Measured on `docker-local` on 2026-12-19. The wsl run measured 969117696 bytes, and the larger value is kept.
/// Local measurement, see the #1711 comment.
/// Not measured on a cloud machine.
/// It holds no agent reserve, because nobody measured one.
pub const RESERVE_BYTES: u64 = 1_093_480_448;

/// A suggested job budget: floor((`limit` - `reserve`) / `per_job`), at least 1 and at most `cpus`.
///
/// It is a target for a scheduler. Nothing enforces it as a limit.
/// The minimum is 1, also when `reserve` is larger than `limit`.
/// Each separate Cargo run has one job slot of its own, so more jobs than this can run at the same time.
pub fn max_jobs(limit: u64, reserve: u64, per_job: NonZeroU64, cpus: NonZeroU32) -> u32 {
    let fit = limit.saturating_sub(reserve) / per_job;
    u32::try_from(fit).unwrap_or(u32::MAX).clamp(1, cpus.get())
}

/// The suggested job budget of this machine, from its memory limit and CPU count.
/// None means that the memory limit or the CPU count is unknown. The caller then does not guess a job count.
///
/// The CPU count takes the affinity mask and the cgroup CPU quota into account, per the std 1.97.0 docs.
/// It can overcount when those cannot be read, and the memory term still applies then.
#[cfg(target_os = "linux")]
pub fn read_max_jobs() -> Option<u32> {
    let limit = crate::cgroup::read_memory_limit()?;
    let cpus = std::thread::available_parallelism().ok()?;
    let cpus = NonZeroU32::try_from(cpus).unwrap_or(NonZeroU32::MAX);
    Some(max_jobs(limit, RESERVE_BYTES, PER_JOB_BYTES, cpus))
}

/// The suggested job budget. None: only Linux has cgroup files to read.
#[cfg(not(target_os = "linux"))]
pub fn read_max_jobs() -> Option<u32> {
    None
}

#[cfg(test)]
#[path = "budget_tests.rs"]
mod tests;
