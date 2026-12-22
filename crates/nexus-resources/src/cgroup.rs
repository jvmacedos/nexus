//! The memory limit that applies to this process, from its cgroup v2 files. [`memory_limit`] is pure and reads text.

use std::io;

/// The lowest `memory.max` of the process's cgroup and its ancestors, capped at `mem_total`.
/// None without a cgroup v2 line or a cgroup v2 mount, on a read fault at any level, or when a `memory.max` is neither `max` nor a number.
/// None also when a v1 line names the `memory` controller, or when the v2 path is not absolute or holds a `..`.
///
/// `self_cgroup` is the text of the process's own cgroup file. `cgroup2_mounted` says that the mount is visible.
/// Without it, every `memory.max` looks missing, and a real limit goes unseen.
/// `memory_max(level)` answers for one cgroup path:
/// `Ok(Some(text))` is the file's text, `Ok(None)` is a missing file, and `Err` is any other read fault.
pub fn memory_limit(
    self_cgroup: &str,
    cgroup2_mounted: bool,
    memory_max: impl Fn(&str) -> io::Result<Option<String>>,
    mem_total: u64,
) -> Option<u64> {
    if !cgroup2_mounted {
        return None;
    }
    // A hybrid host shows a v2 line next to v1 lines, and its memory controller is on v1.
    let memory_on_v1 = self_cgroup.lines().any(|line| {
        let mut fields = line.splitn(3, ':');
        fields
            .nth(1)
            .is_some_and(|controllers| controllers.split(',').any(|name| name == "memory"))
    });
    if memory_on_v1 {
        return None;
    }
    // Linux writes the cgroup name verbatim. Only the newline ends it.
    let path = self_cgroup
        .split_terminator('\n')
        .find_map(|line| line.strip_prefix("0::"))?;
    // A `..` component means the process sits outside its cgroup namespace, so the walk would leave the namespace root.
    if !path.starts_with('/') || path.split('/').any(|component| component == "..") {
        return None;
    }
    let mut limit = mem_total;
    for level in levels(path) {
        let Some(text) = memory_max(level).ok()? else {
            continue;
        };
        let text = text.trim();
        if text != "max" {
            limit = limit.min(text.parse::<u64>().ok()?);
        }
    }
    Some(limit)
}

/// The path, then each parent, then `/`. The path `/` gives one level.
fn levels(path: &str) -> impl Iterator<Item = &str> {
    std::iter::successors(Some(path), |level| match *level {
        "/" => None,
        _ => Some(match level.rfind('/') {
            Some(cut) if cut > 0 => &level[..cut],
            _ => "/",
        }),
    })
}

/// Turns the result of reading one `memory.max` into the answer [`memory_limit`] takes.
/// Only a missing file means "no limit"; any other read error stays a fault.
pub fn not_found_as_none(read: io::Result<String>) -> io::Result<Option<String>> {
    match read {
        Ok(text) => Ok(Some(text)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// This process's memory limit, read from its cgroup v2 files.
/// None without cgroup v2, or on any read fault other than a missing `memory.max`. A None means "do not guess".
#[cfg(target_os = "linux")]
pub fn read_memory_limit() -> Option<u64> {
    use std::path::Path;

    let own_cgroup = std::fs::read_to_string("/proc/self/cgroup").ok()?;
    let mem_total = crate::procfs::system().ok()?.mem_total_kb.saturating_mul(1024);
    // A zero MemTotal means `/proc/meminfo` had no parsable line, so there is nothing to cap against.
    if mem_total == 0 {
        return None;
    }
    let root = Path::new("/sys/fs/cgroup");
    // Every cgroup v2 mount root has this file. A chroot or a sandbox can hide the mount.
    let mounted = root.join("cgroup.controllers").is_file();
    let memory_max = |level: &str| {
        let file = root.join(level.trim_start_matches('/')).join("memory.max");
        not_found_as_none(std::fs::read_to_string(file))
    };
    memory_limit(&own_cgroup, mounted, memory_max, mem_total)
}

/// This process's memory limit. None: only Linux has cgroup files to read.
#[cfg(not(target_os = "linux"))]
pub fn read_memory_limit() -> Option<u64> {
    None
}

#[cfg(test)]
#[path = "cgroup_tests.rs"]
mod tests;
