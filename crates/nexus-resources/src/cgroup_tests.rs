use super::*;

/// MemTotal of the docker-local run, in bytes.
const MEM_TOTAL: u64 = 8_133_562_368;

/// A reader that has text for the listed levels and no file for any other level.
fn files<'a>(table: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> io::Result<Option<String>> + 'a {
    move |level| {
        Ok(table
            .iter()
            .find(|(path, _)| *path == level)
            .map(|(_, text)| (*text).to_string()))
    }
}

#[test]
fn a_limit_on_the_own_cgroup_applies() {
    let memory_max = files(&[("/agents/run", "4294967296\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(4_294_967_296)
    );
}

#[test]
fn a_limit_on_an_ancestor_applies() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/agents", "6442450944\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(6_442_450_944)
    );
}

#[test]
fn the_lower_limit_wins() {
    let memory_max = files(&[("/agents/run", "6442450944\n"), ("/agents", "4294967296\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(4_294_967_296)
    );
}

#[test]
fn a_limit_on_the_root_applies_to_a_nested_path() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/", "4294967296\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(4_294_967_296)
    );
}

#[test]
fn max_on_every_level_means_mem_total() {
    let memory_max = files(&[("/agents/run", "max\n"), ("/agents", "max\n"), ("/", "max\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(MEM_TOTAL)
    );
}

#[test]
fn a_missing_file_means_no_limit_at_that_level() {
    // The wsl capture: the own level says `max` and the root level has no file.
    let memory_max = files(&[("/non-systemd", "max\n")]);
    assert_eq!(
        memory_limit("0::/non-systemd\n", true, memory_max, MEM_TOTAL),
        Some(MEM_TOTAL)
    );
}

#[test]
fn a_limit_above_mem_total_gives_mem_total() {
    let memory_max = files(&[("/agents/run", "17179869184\n")]);
    assert_eq!(
        memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL),
        Some(MEM_TOTAL)
    );
}

#[test]
fn no_cgroup2_mount_gives_none() {
    // A hidden mount reads like a tree with no limits: every file is missing.
    assert_eq!(memory_limit("0::/agents/run\n", false, files(&[]), MEM_TOTAL), None);
}

#[test]
fn no_cgroup_v2_line_gives_none() {
    assert_eq!(
        memory_limit("1:name=systemd:/user.slice\n", true, files(&[]), MEM_TOTAL),
        None
    );
}

#[test]
fn a_v1_memory_controller_gives_none() {
    let text = "5:memory:/user.slice\n1:name=systemd:/user.slice\n0::/user.slice\n";
    assert_eq!(memory_limit(text, true, files(&[]), MEM_TOTAL), None);
    // The controller can share its line with another one.
    let joined = "4:cpu,memory:/user.slice\n0::/user.slice\n";
    assert_eq!(memory_limit(joined, true, files(&[]), MEM_TOTAL), None);
}

#[test]
fn a_v1_line_without_memory_keeps_the_limit() {
    let text = "1:name=systemd:/user.slice\n0::/user.slice\n";
    assert_eq!(memory_limit(text, true, files(&[]), MEM_TOTAL), Some(MEM_TOTAL));
}

#[test]
fn a_memory_max_that_is_not_a_u64_gives_none() {
    // One more than u64::MAX.
    let memory_max = files(&[("/agents/run", "18446744073709551616\n")]);
    assert_eq!(memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL), None);
}

#[test]
fn a_read_fault_on_an_ancestor_gives_none() {
    let memory_max = |level: &str| match level {
        "/agents/run" => Ok(Some("4294967296\n".to_string())),
        "/agents" => Err(io::Error::from(io::ErrorKind::PermissionDenied)),
        _ => Ok(None),
    };
    assert_eq!(memory_limit("0::/agents/run\n", true, memory_max, MEM_TOTAL), None);
}

#[test]
fn a_path_that_climbs_out_gives_none() {
    assert_eq!(memory_limit("0::/../outside\n", true, files(&[]), MEM_TOTAL), None);
}

#[test]
fn a_relative_path_gives_none() {
    assert_eq!(memory_limit("0::relative\n", true, files(&[]), MEM_TOTAL), None);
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
    assert_eq!(
        memory_limit("0::/agents/run \n", true, memory_max, MEM_TOTAL),
        Some(7_059_820_544)
    );
}
