use super::*;
use crate::cgroup::memory_use;

fn per_job(bytes: u64) -> NonZeroU64 {
    NonZeroU64::new(bytes).expect("a per-job cost above zero")
}

fn cpus(n: u32) -> NonZeroU32 {
    NonZeroU32::new(n).expect("at least one CPU")
}

// The numbers below are local measurements. They are literals, so these tests do not change when
// measurements from a cloud machine replace the constant.
#[test]
fn a_low_mem_available_caps_the_budget() {
    // The idle test container: its limit and its use alone allow 2 jobs.
    let budget = |mem_available| {
        let read = |level: &str, file: &str| {
            Ok((level == "/").then(|| {
                match file {
                    "memory.max" => "7059820544\n",
                    "memory.current" => "2349056\n",
                    _ => "inactive_file 0\n",
                }
                .to_string()
            }))
        };
        let memory = memory_use("0::/\n", true, read, 8_133_562_368, mem_available).expect("a limit");
        max_jobs(memory.limit, memory.in_use, per_job(3_326_742_528), cpus(4))
    };
    assert_eq!(budget(8_133_562_368), 2);
    assert_eq!(budget(6_334_943_232), 1);
}

#[test]
fn a_tiny_machine_gets_one_job() {
    // Memory alone allows 0 jobs (0.32 before the floor).
    assert_eq!(
        max_jobs(2_147_483_648, 1_093_480_448, per_job(3_326_742_528), cpus(4)),
        1
    );
}

#[test]
fn the_cpu_count_caps_the_jobs() {
    // Memory alone allows 20 jobs (20.33 before the floor).
    assert_eq!(
        max_jobs(68_719_476_736, 1_093_480_448, per_job(3_326_742_528), cpus(4)),
        4
    );
}

#[test]
fn use_above_the_limit_gives_one_job() {
    assert_eq!(max_jobs(536_870_912, 1_093_480_448, per_job(3_326_742_528), cpus(4)), 1);
}

#[test]
fn the_mem_total_of_the_docker_host_gives_two_jobs() {
    // Memory alone allows 2 jobs (2.12 before the floor).
    assert_eq!(
        max_jobs(8_133_562_368, 1_093_480_448, per_job(3_326_742_528), cpus(4)),
        2
    );
}
