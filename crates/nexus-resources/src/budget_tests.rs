use super::*;
use crate::cgroup::memory_limit;

fn per_job(bytes: u64) -> NonZeroU64 {
    NonZeroU64::new(bytes).expect("a per-job cost above zero")
}

fn cpus(n: u32) -> NonZeroU32 {
    NonZeroU32::new(n).expect("at least one CPU")
}

// The numbers below are the local measurements behind the constants: the limit of the docker-local run, the larger
// per-job peak (from wsl) and the docker-local reserve. They are literals, so this test does not change when
// measurements from a cloud machine replace the constants.
#[test]
fn the_docker_capture_gives_one_job() {
    let own_cgroup = "0::/\n";
    let memory_max = |level: &str| Ok((level == "/").then(|| "7059820544\n".to_string()));
    let limit = memory_limit(own_cgroup, true, memory_max, 8_133_562_368).expect("a limit");
    assert_eq!(limit, 7_059_820_544);
    assert_eq!(max_jobs(limit, 1_093_480_448, per_job(3_326_742_528), cpus(4)), 1);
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
fn a_limit_below_the_reserve_gives_one_job() {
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
