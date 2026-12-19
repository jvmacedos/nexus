#![forbid(unsafe_code)]
//! Death proofs of the rig (D-18): four ways to decide that a child fifo has no holder left.
//!
//! ```text
//! spike-jobserver proof --fifo PATH --pgid G [--cgroup DIR] [--ignore PID,...] [--reps 5]
//! ```
//!
//! A proof answers `alive` when it still finds a holder, `dead` when it finds none, and `untestable` when it cannot
//! run. Printed rows are `proof,verdict,scan_ms,procs_scanned,skipped`. `scan_ms` is the median of `--reps` runs.
//! A slow proof is acceptable (D-19): it runs once per session end.
//!
//! The scans skip this process and every `--ignore` pid, because the host that lends tokens holds the fifo itself.

use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::Instant;

use nix::errno::Errno;
use nix::sys::signal::killpg;
use nix::unistd::Pid;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Pgrp,
    Env,
    Fd,
    Cgroup,
    EnvFd,
}

impl Kind {
    pub fn parse(text: &str) -> Result<Self, String> {
        match text {
            "pgrp" => Ok(Self::Pgrp),
            "env" => Ok(Self::Env),
            "fd" => Ok(Self::Fd),
            "cgroup" => Ok(Self::Cgroup),
            "env+fd" => Ok(Self::EnvFd),
            other => Err(format!("unknown proof {other} (pgrp, env, fd, cgroup or env+fd)")),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Pgrp => "pgrp",
            Self::Env => "env",
            Self::Fd => "fd",
            Self::Cgroup => "cgroup",
            Self::EnvFd => "env+fd",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Verdict {
    Alive,
    Dead,
    Untestable,
}

impl Verdict {
    fn name(self) -> &'static str {
        match self {
            Self::Alive => "alive",
            Self::Dead => "dead",
            Self::Untestable => "untestable",
        }
    }
}

/// What a proof looks at.
pub struct Target {
    pub fifo: PathBuf,
    pub pgid: i32,
    pub cgroup: Option<PathBuf>,
    pub ignore: Vec<u32>,
}

pub struct Scan {
    pub verdict: Verdict,
    pub procs: usize,
    pub skipped: usize,
}

impl Scan {
    fn of(verdict: Verdict) -> Self {
        Self {
            verdict,
            procs: 0,
            skipped: 0,
        }
    }
}

/// Runs one proof once.
pub fn check(kind: Kind, target: &Target) -> Result<Scan, String> {
    match kind {
        Kind::Pgrp => pgrp(target.pgid),
        Kind::Env => env(target),
        Kind::Fd => fd(target),
        Kind::Cgroup => cgroup(target),
        Kind::EnvFd => {
            let env_scan = env(target)?;
            let fd_scan = fd(target)?;
            let alive = env_scan.verdict == Verdict::Alive || fd_scan.verdict == Verdict::Alive;
            Ok(Scan {
                verdict: if alive { Verdict::Alive } else { Verdict::Dead },
                procs: env_scan.procs.max(fd_scan.procs),
                skipped: env_scan.skipped.max(fd_scan.skipped),
            })
        }
    }
}

/// (a) Signal 0 to the group: ESRCH means no process of the group is left. EPERM means one exists that this user
/// may not signal, which is also alive.
fn pgrp(pgid: i32) -> Result<Scan, String> {
    if pgid <= 1 {
        return Err(format!("--pgid {pgid} is not a child group"));
    }
    match killpg(Pid::from_raw(pgid), None) {
        Ok(()) | Err(Errno::EPERM) => Ok(Scan::of(Verdict::Alive)),
        Err(Errno::ESRCH) => Ok(Scan::of(Verdict::Dead)),
        Err(e) => Err(format!("killpg: {e}")),
    }
}

/// The pids in /proc that a scan may read: not this process, not an ignored one.
fn pids(target: &Target) -> Result<Vec<u32>, String> {
    let me = std::process::id();
    let entries = fs::read_dir("/proc").map_err(|e| format!("read /proc: {e}"))?;
    let mut found = Vec::new();
    for entry in entries.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else {
            continue;
        };
        if pid != me && !target.ignore.contains(&pid) {
            found.push(pid);
        }
    }
    Ok(found)
}

/// True when `byte` can continue a path name, so a match that touches it is a longer path.
fn path_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-' | b'/')
}

/// True when `hay` holds `needle` as a whole path: `child-1` must not match inside `child-10`.
fn holds_path(hay: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() || hay.len() < needle.len() {
        return false;
    }
    hay.windows(needle.len()).enumerate().any(|(at, window)| {
        window == needle
            && (at == 0 || !path_byte(hay[at - 1]))
            && hay.get(at + needle.len()).is_none_or(|next| !path_byte(*next))
    })
}

/// (b) Some process has the fifo path in its initial environment.
fn env(target: &Target) -> Result<Scan, String> {
    let needle = target.fifo.as_os_str().as_encoded_bytes();
    let (mut procs, mut skipped, mut alive) = (0, 0, false);
    for pid in pids(target)? {
        match fs::read(format!("/proc/{pid}/environ")) {
            Ok(bytes) => {
                procs += 1;
                alive |= holds_path(&bytes, needle);
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => skipped += 1,
        }
    }
    Ok(Scan {
        verdict: if alive { Verdict::Alive } else { Verdict::Dead },
        procs,
        skipped,
    })
}

/// (c) Some process holds the fifo open: its fd link names the path, or the fd has the fifo's device and inode.
fn fd(target: &Target) -> Result<Scan, String> {
    let fifo = fs::metadata(&target.fifo).map_err(|e| format!("stat {}: {e}", target.fifo.display()))?;
    let (mut procs, mut skipped, mut alive) = (0, 0, false);
    for pid in pids(target)? {
        let dir = match fs::read_dir(format!("/proc/{pid}/fd")) {
            Ok(dir) => dir,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => {
                skipped += 1;
                continue;
            }
        };
        procs += 1;
        for link in dir.flatten() {
            let Ok(to) = fs::read_link(link.path()) else {
                continue;
            };
            if to == target.fifo {
                alive = true;
            } else if to.is_absolute()
                && let Ok(meta) = fs::metadata(link.path())
            {
                alive |= meta.dev() == fifo.dev() && meta.ino() == fifo.ino();
            }
        }
    }
    Ok(Scan {
        verdict: if alive { Verdict::Alive } else { Verdict::Dead },
        procs,
        skipped,
    })
}

/// (d) The child's own cgroup has no process. A cgroup that systemd already removed is empty.
fn cgroup(target: &Target) -> Result<Scan, String> {
    let Some(dir) = &target.cgroup else {
        return Ok(Scan::of(Verdict::Untestable));
    };
    match fs::read_to_string(dir.join("cgroup.procs")) {
        Ok(text) => {
            let procs = text.lines().filter(|l| !l.trim().is_empty()).count();
            Ok(Scan {
                verdict: if procs > 0 { Verdict::Alive } else { Verdict::Dead },
                procs,
                skipped: 0,
            })
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Scan::of(Verdict::Dead)),
        Err(e) => Err(format!("read {}: {e}", dir.display())),
    }
}

/// The cgroup directory of `pid`: /sys/fs/cgroup plus the path on the `0::` line. None when it cannot be read.
pub fn cgroup_dir_of(pid: u32) -> Option<PathBuf> {
    let text = fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()?;
    let path = text.lines().find_map(|l| l.strip_prefix("0::"))?;
    Some(Path::new("/sys/fs/cgroup").join(path.trim_start_matches('/')))
}

/// Runs a proof `reps` times. Returns the last scan and the median time in milliseconds.
pub fn timed(kind: Kind, target: &Target, reps: usize) -> Result<(Scan, f64), String> {
    if reps == 0 {
        return Err("--reps must be at least 1".to_string());
    }
    let mut times = Vec::with_capacity(reps);
    let mut last = Scan::of(Verdict::Untestable);
    for _ in 0..reps {
        let started = Instant::now();
        last = check(kind, target)?;
        times.push(started.elapsed().as_secs_f64() * 1000.0);
    }
    times.sort_by(f64::total_cmp);
    Ok((last, times[times.len() / 2]))
}

/// `proof --fifo PATH --pgid G [--cgroup DIR] [--ignore PID,...] [--reps 5]`: one row per proof.
pub fn run(args: &[String]) -> Result<(), String> {
    let ignore = match crate::flag(args, "--ignore") {
        Ok(list) => list
            .split(',')
            .filter(|p| !p.is_empty())
            .map(|p| p.parse::<u32>().map_err(|_| format!("--ignore holds a bad pid: {p}")))
            .collect::<Result<Vec<_>, _>>()?,
        Err(_) => Vec::new(),
    };
    let pgid = i32::try_from(crate::count_flag(args, "--pgid")?).map_err(|_| "--pgid is too large".to_string())?;
    let target = Target {
        fifo: PathBuf::from(crate::flag(args, "--fifo")?),
        pgid,
        cgroup: crate::flag(args, "--cgroup").ok().map(PathBuf::from),
        ignore,
    };
    let reps = crate::opt_count(args, "--reps", 5)?;
    for kind in [Kind::Pgrp, Kind::Env, Kind::Fd, Kind::Cgroup] {
        let (scan, ms) = timed(kind, &target, reps)?;
        let ms = if scan.verdict == Verdict::Untestable {
            "na".to_string()
        } else {
            format!("{ms:.2}")
        };
        crate::say(&format!(
            "{},{},{ms},{},{}",
            kind.name(),
            scan.verdict.name(),
            scan.procs,
            scan.skipped
        ))?;
    }
    Ok(())
}
