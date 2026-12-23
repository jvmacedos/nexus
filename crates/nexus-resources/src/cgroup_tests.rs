use super::*;

/// MemTotal of the docker-local run, in bytes.
const MEM_TOTAL: u64 = 8_133_562_368;

/// A reader that has a `memory.max` for the listed levels and no file for any other level.
/// A listed level has no memory in use.
fn files<'a>(table: &'a [(&'a str, &'a str)]) -> impl Fn(&str, &str) -> io::Result<Option<String>> + 'a {
    move |level, file| {
        Ok(table.iter().find(|(path, _)| *path == level).map(|(_, max)| {
            match file {
                "memory.max" => max,
                "memory.current" => "0\n",
                _ => "inactive_file 0\n",
            }
            .to_string()
        }))
    }
}

/// A reader for limited levels: each path with its `memory.max`, `memory.current` and `inactive_file`.
fn used<'a>(table: &'a [(&'a str, u64, u64, u64)]) -> impl Fn(&str, &str) -> io::Result<Option<String>> + 'a {
    move |level, file| {
        Ok(table
            .iter()
            .find(|(path, ..)| *path == level)
            .map(|(_, max, current, inactive)| match file {
                "memory.max" => format!("{max}\n"),
                "memory.current" => format!("{current}\n"),
                _ => format!("anon 4096\ninactive_file {inactive}\nactive_file 8192\n"),
            }))
    }
}

/// The limit alone, on a machine whose memory is all available.
fn limit_of(
    self_cgroup: &str,
    cgroup2_mounted: bool,
    read: impl Fn(&str, &str) -> io::Result<Option<String>>,
) -> Option<u64> {
    memory_use(self_cgroup, cgroup2_mounted, read, MEM_TOTAL, MEM_TOTAL).map(|memory| memory.limit)
}

#[test]
fn a_limit_on_the_own_cgroup_applies() {
    let memory_max = files(&[("/agents/run", "4294967296\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(4_294_967_296));
}

#[test]
fn a_limit_on_an_ancestor_applies() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/agents", "6442450944\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(6_442_450_944));
}

#[test]
fn the_lower_limit_wins() {
    let memory_max = files(&[("/agents/run", "6442450944\n"), ("/agents", "4294967296\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(4_294_967_296));
}

#[test]
fn a_limit_on_the_root_applies_to_a_nested_path() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/", "4294967296\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(4_294_967_296));
}

#[test]
fn max_on_every_level_means_mem_total() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/agents", "max\n"), ("/", "max\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(MEM_TOTAL));
}

#[test]
fn a_missing_file_means_no_limit_at_that_level() {
    // The wsl capture: the own level says `max` and the root level has no file.
    let memory_max = files(&[("/non-systemd", "max\n")]);
    assert_eq!(limit_of("0::/non-systemd\n", true, memory_max), Some(MEM_TOTAL));
}

#[test]
fn a_limit_above_mem_total_gives_mem_total() {
    let memory_max = files(&[("/agents/run", "17179869184\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), Some(MEM_TOTAL));
}

#[test]
fn no_cgroup2_mount_gives_none() {
    // A hidden mount reads like a tree with no limits: every file is missing.
    assert_eq!(limit_of("0::/agents/run\n", false, files(&[])), None);
}

#[test]
fn no_cgroup_v2_line_gives_none() {
    assert_eq!(limit_of("1:name=systemd:/user.slice\n", true, files(&[])), None);
}

#[test]
fn a_v1_memory_controller_gives_none() {
    let text = "5:memory:/user.slice\n1:name=systemd:/user.slice\n0::/user.slice\n";
    assert_eq!(limit_of(text, true, files(&[])), None);
    // The controller can share its line with another one.
    let joined = "4:cpu,memory:/user.slice\n0::/user.slice\n";
    assert_eq!(limit_of(joined, true, files(&[])), None);
}

#[test]
fn a_v1_line_without_memory_keeps_the_limit() {
    let text = "1:name=systemd:/user.slice\n0::/user.slice\n";
    assert_eq!(limit_of(text, true, files(&[])), Some(MEM_TOTAL));
}

#[test]
fn a_memory_max_that_is_not_a_u64_gives_none() {
    // One more than u64::MAX.
    let memory_max = files(&[("/agents/run", "18446744073709551616\n")]);
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), None);
}

#[test]
fn a_read_fault_on_an_ancestor_gives_none() {
    let memory_max = |level: &str, _: &str| match level {
        "/agents/run" => Ok(Some("4294967296\n".to_string())),
        "/agents" => Err(io::Error::from(io::ErrorKind::PermissionDenied)),
        _ => Ok(None),
    };
    assert_eq!(limit_of("0::/agents/run\n", true, memory_max), None);
}

#[test]
fn a_path_that_climbs_out_gives_none() {
    assert_eq!(limit_of("0::/../outside\n", true, files(&[])), None);
}

#[test]
fn a_relative_path_gives_none() {
    assert_eq!(limit_of("0::relative\n", true, files(&[])), None);
}

#[test]
fn only_not_found_means_a_missing_file() {
    let missing = not_found_as_none(Err(io::Error::from(io::ErrorKind::NotFound)));
    assert_eq!(missing.expect("a missing file is not a fault"), None);
    let found = not_found_as_none(Ok("max\n".to_string()));
    assert_eq!(found.expect("a read file is not a fault"), Some("max\n".to_string()));
    let denied = not_found_as_none(Err(io::Error::from(io::ErrorKind::PermissionDenied)));
    assert_eq!(
        denied.expect_err("any other error stays a fault").kind(),
        io::ErrorKind::PermissionDenied
    );
}

#[test]
fn a_cgroup_name_keeps_its_trailing_space() {
    let memory_max = files(&[("/agents/run ", "7059820544\n")]);
    assert_eq!(limit_of("0::/agents/run \n", true, memory_max), Some(7_059_820_544));
}

#[test]
fn inactive_file_is_not_memory_in_use() {
    let read = used(&[("/agents/run", 4_294_967_296, 3_000_000_000, 1_000_000_000)]);
    assert_eq!(
        memory_use("0::/agents/run\n", true, read, MEM_TOTAL, MEM_TOTAL),
        Some(MemoryUse {
            limit: 4_294_967_296,
            in_use: 2_000_000_000
        })
    );
}

#[test]
fn the_level_with_the_least_room_wins() {
    // The parent has the higher limit and the smaller room.
    let read = used(&[
        ("/agents/run", 4_294_967_296, 1_000_000_000, 0),
        ("/agents", 6_442_450_944, 6_000_000_000, 0),
    ]);
    assert_eq!(
        memory_use("0::/agents/run\n", true, read, MEM_TOTAL, MEM_TOTAL),
        Some(MemoryUse {
            limit: 6_442_450_944,
            in_use: 6_000_000_000
        })
    );
}

#[test]
fn without_a_limit_the_use_comes_from_mem_available() {
    let read = files(&[("/agents/run", "max\n")]);
    assert_eq!(
        memory_use("0::/agents/run\n", true, read, MEM_TOTAL, 7_164_444_672),
        Some(MemoryUse {
            limit: MEM_TOTAL,
            in_use: 969_117_696
        })
    );
}

#[test]
fn a_limited_level_without_its_use_gives_none() {
    for (current, stat) in [
        (None, Some("inactive_file 0\n")),
        (Some("4096\n"), None),
        (Some("4096\n"), Some("anon 4096\n")),
    ] {
        let read = |_: &str, file: &str| {
            let text = match file {
                "memory.max" => Some("4294967296\n"),
                "memory.current" => current,
                _ => stat,
            };
            Ok(text.map(str::to_string))
        };
        assert_eq!(limit_of("0::/\n", true, read), None);
    }
}
