//! The memory limit and the memory in use of this process, from its cgroup v2 files. [`memory_use`] is pure and reads text.

use std::io;

/// The memory that bounds this process, at the time of the read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryUse {
    /// The `memory.max` of the limited level with the least room, capped at `MemTotal`.
    /// `MemTotal` when no level has a limit.
    pub limit: u64,
    /// The part of `limit` that a new job cannot use. It can be larger than `limit`.
    pub in_use: u64,
}

/// The memory limit and the memory in use, from the process's cgroup and its ancestors.
/// A limited level is one with a number in `memory.max`. Its use is `memory.current` minus `inactive_file`,
/// because the kernel can take back that page cache. The answer is the limited level with the least room.
/// Without a limited level, the limit is `mem_total` and the use is `mem_total` minus `mem_available`.
///
/// The returned `in_use` is the part of the limit that a new job cannot use.
/// It includes the `mem_available` cap, because other processes also use the memory of this machine.
/// When `mem_available` is less than the room of the level, `in_use` is `limit` minus `mem_available`.
/// Then `in_use` is more than the memory that the level itself uses.
///
/// None without a cgroup v2 line or a cgroup v2 mount, on a read fault at any level, or when a `memory.max` is neither `max` nor a number.
/// None also when a limited level has no `memory.current` or `inactive_file` number.
/// None also when a v1 line names the `memory` controller, or when the v2 path is not absolute or holds a `..`.
///
/// `self_cgroup` is the text of the process's own cgroup file. `cgroup2_mounted` says that the mount is visible.
/// Without it, every `memory.max` looks missing, and a real limit goes unseen.
/// `read(level, file)` answers for one file of one cgroup path:
/// `Ok(Some(text))` is the file's text, `Ok(None)` is a missing file, and `Err` is any other read fault.
///
/// The walk does not read `memory.high`. That file holds the soft limit of a level.
/// Above it, the kernel throttles the cgroup and reclaims its memory, and a build can become very slow.
/// A level with a `memory.high` below its `memory.max` makes this room larger than the memory a build can use fast.
pub fn memory_use(
    self_cgroup: &str,
    cgroup2_mounted: bool,
    read: impl Fn(&str, &str) -> io::Result<Option<String>>,
    mem_total: u64,
    mem_available: u64,
) -> Option<MemoryUse> {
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
    let mut tightest = MemoryUse {
        limit: mem_total,
        in_use: 0,
    };
    for level in levels(path) {
        let Some(text) = read(level, "memory.max").ok()? else {
            continue;
        };
        let text = text.trim();
        if text == "max" {
            continue;
        }
        let limit = text.parse::<u64>().ok()?.min(mem_total);
        let in_use = level_use(level, &read)?;
        if limit.saturating_sub(in_use) < tightest.limit.saturating_sub(tightest.in_use) {
            tightest = MemoryUse { limit, in_use };
        }
    }
    tightest.in_use = tightest.in_use.max(tightest.limit.saturating_sub(mem_available));
    Some(tightest)
}

/// The memory in use of one level: `memory.current` minus the `inactive_file` line of `memory.stat`.
fn level_use(level: &str, read: impl Fn(&str, &str) -> io::Result<Option<String>>) -> Option<u64> {
    let current = read(level, "memory.current").ok()??.trim().parse::<u64>().ok()?;
    let stat = read(level, "memory.stat").ok()??;
    let inactive_file = stat
        .lines()
        .find_map(|line| line.strip_prefix("inactive_file "))?
        .parse::<u64>()
        .ok()?;
    Some(current.saturating_sub(inactive_file))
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

/// Turns the result of reading one cgroup file into the answer [`memory_use`] takes.
/// Only a missing file gives None; any other read error stays a fault.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn not_found_as_none(read: io::Result<String>) -> io::Result<Option<String>> {
    match read {
        Ok(text) => Ok(Some(text)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// This process's memory limit and memory in use, read now from its cgroup v2 files and `/proc/meminfo`.
/// None without cgroup v2, when `/proc/meminfo` cannot be read, or when [`memory_use`] gives None. A None means "do not guess".
#[cfg(target_os = "linux")]
pub fn read_memory_use() -> Option<MemoryUse> {
    use std::path::Path;

    let own_cgroup = std::fs::read_to_string("/proc/self/cgroup").ok()?;
    let system = crate::procfs::system().ok()?;
    let mem_total = system.mem_total_kb.saturating_mul(1024);
    let mem_available = system.mem_available_kb.saturating_mul(1024);
    // A zero value means `/proc/meminfo` had no parsable line for it.
    if mem_total == 0 || mem_available == 0 {
        return None;
    }
    let root = Path::new("/sys/fs/cgroup");
    // Every cgroup v2 mount root has this file. A chroot or a sandbox can hide the mount.
    let mounted = root.join("cgroup.controllers").is_file();
    let read = |level: &str, file: &str| {
        let path = root.join(level.trim_start_matches('/')).join(file);
        not_found_as_none(std::fs::read_to_string(path))
    };
    memory_use(&own_cgroup, mounted, read, mem_total, mem_available)
}

/// This process's memory limit and memory in use. None: only Linux has cgroup files to read.
#[cfg(not(target_os = "linux"))]
pub fn read_memory_use() -> Option<MemoryUse> {
    None
}

#[cfg(test)]
#[path = "cgroup_tests.rs"]
mod tests;
