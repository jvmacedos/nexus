#![forbid(unsafe_code)]
//! Machine pool of the rig: one budget of tokens, one fifo per child, a lender that moves tokens between them.
//!
//! ```text
//! spike-jobserver pool --tokens T --dir DIR --var NAME --tick-ms 50 --signal poll|fionread
//!                      --proof pgrp|env|fd|cgroup|env+fd --log FILE --child CMD [--child CMD ...]
//! ```
//!
//! This is the spike's scheduler for the Plan 04 scheduler arm. It is not Phase 4's `PoolCore`.
//!
//! Each child runs `sh -c CMD` in its own process group, with NAME set to a jobserver on its own fifo. Each tick the
//! lender visits the live children round robin. It writes one byte to a child whose fifo is empty by the chosen
//! signal while the pool has a free token. When a child exits, the chosen death proof must say dead before the pool
//! credits back everything it lent that child, the idle bytes and the bytes that the dead holders took. A child that
//! still looks alive after 2 s is quarantined: nothing is credited.
//!
//! With `--proof cgroup` each child runs inside `systemd-run --user --scope`, so that it has a cgroup of its own.
//!
//! Log rows are `t,event,child,free,lent_child,lent_total,detail`, one write per event. The last stdout line is
//! `budget=T free=F lent_total=L reclaimed=R quarantined=Q`. The exit code is the number of children that did not exit 0.

use std::fs::{File, OpenOptions};
use std::io::Write;
use std::os::fd::AsFd;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use crate::{fifo, proof};

/// Variables that a child must not inherit from the caller: only NAME names a jobserver.
const CLEARED: [&str; 4] = ["CARGO_MAKEFLAGS", "MAKEFLAGS", "MFLAGS", "CARGO_BUILD_JOBS"];

/// How long a dead-looking child may keep a holder alive before it is quarantined.
const PROOF_DEADLINE: Duration = Duration::from_secs(2);

#[derive(Clone, Copy, PartialEq, Eq)]
enum Signal {
    Poll,
    Fionread,
}

struct Opts {
    tokens: usize,
    dir: PathBuf,
    var: String,
    tick: Duration,
    signal: Signal,
    proof: proof::Kind,
    log: PathBuf,
    children: Vec<String>,
}

#[derive(PartialEq, Eq)]
enum State {
    Live,
    Reclaimed,
    Quarantined,
}

struct Slot {
    child: Child,
    pgid: i32,
    fifo: PathBuf,
    host: File,
    cgroup: Option<PathBuf>,
    lent: usize,
    state: State,
    failed: bool,
}

struct Log {
    file: File,
    start: Instant,
}

impl Log {
    fn create(path: &PathBuf) -> Result<Self, String> {
        let mut file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .map_err(|e| format!("open {}: {e}", path.display()))?;
        file.write_all(b"t,event,child,free,lent_child,lent_total,detail\n")
            .map_err(|e| format!("write log: {e}"))?;
        Ok(Self {
            file,
            start: Instant::now(),
        })
    }

    fn event(
        &mut self,
        event: &str,
        child: Option<usize>,
        free: usize,
        slots: &[Slot],
        detail: &str,
    ) -> Result<(), String> {
        let lent_total: usize = slots.iter().map(|s| s.lent).sum();
        let (name, lent_child) = match child {
            Some(i) => (i.to_string(), slots[i].lent.to_string()),
            None => ("na".to_string(), "na".to_string()),
        };
        let line = format!(
            "{:.3},{event},{name},{free},{lent_child},{lent_total},{detail}\n",
            self.start.elapsed().as_secs_f64()
        );
        self.file
            .write_all(line.as_bytes())
            .map_err(|e| format!("write log: {e}"))
    }
}

fn parse(args: &[String]) -> Result<Opts, String> {
    let signal = match crate::flag(args, "--signal")?.as_str() {
        "poll" => Signal::Poll,
        "fionread" => Signal::Fionread,
        other => return Err(format!("--signal is poll or fionread, not {other}")),
    };
    let children = crate::flag_all(args, "--child");
    if children.is_empty() {
        return Err("pool needs at least one --child".to_string());
    }
    let tick_ms = u64::try_from(crate::count_flag(args, "--tick-ms")?).map_err(|_| "--tick-ms is too large")?;
    Ok(Opts {
        tokens: crate::count_flag(args, "--tokens")?,
        dir: PathBuf::from(crate::flag(args, "--dir")?),
        var: crate::flag(args, "--var")?,
        tick: Duration::from_millis(tick_ms.max(1)),
        signal,
        proof: proof::Kind::parse(&crate::flag(args, "--proof")?)?,
        log: PathBuf::from(crate::flag(args, "--log")?),
        children,
    })
}

/// Makes the child's fifo, starts the child on it, and opens the fifo for the lender.
fn start_child(opts: &Opts, index: usize, command: &str) -> Result<Slot, String> {
    let fifo_path = opts.dir.join(format!("child-{index}"));
    fifo::make_fifo(&fifo_path)?;
    let host = fifo::open_rdwr(&fifo_path, true)?;
    let unit = format!("spike-pool-{}-{index}", std::process::id());
    let mut cmd = if opts.proof == proof::Kind::Cgroup {
        let mut scoped = Command::new("systemd-run");
        scoped.args([
            "--user",
            "--scope",
            "-q",
            &format!("--unit={unit}"),
            "--",
            "sh",
            "-c",
            command,
        ]);
        scoped
    } else {
        let mut plain = Command::new("sh");
        plain.arg("-c").arg(command);
        plain
    };
    for name in CLEARED {
        cmd.env_remove(name);
    }
    cmd.env(&opts.var, format!("-j --jobserver-auth=fifo:{}", fifo_path.display()))
        .process_group(0)
        .stdin(Stdio::null());
    let child = cmd.spawn().map_err(|e| format!("spawn child {index}: {e}"))?;
    let pid = child.id();
    let pgid = i32::try_from(pid).map_err(|_| "pid is too large".to_string())?;
    let cgroup = if opts.proof == proof::Kind::Cgroup {
        Some(wait_for_scope(pid, &unit)?)
    } else {
        None
    };
    Ok(Slot {
        child,
        pgid,
        fifo: fifo_path,
        host,
        cgroup,
        lent: 0,
        state: State::Live,
        failed: false,
    })
}

/// Waits until `systemd-run` has moved `pid` into its scope, and returns the scope's cgroup directory.
fn wait_for_scope(pid: u32, unit: &str) -> Result<PathBuf, String> {
    let wanted = format!("{unit}.scope");
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Some(dir) = proof::cgroup_dir_of(pid)
            && dir.file_name().is_some_and(|n| n.to_string_lossy() == wanted)
        {
            return Ok(dir);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    Err(format!("the scope {wanted} did not start"))
}

fn is_empty(slot: &Slot, signal: Signal) -> Result<bool, String> {
    match signal {
        Signal::Poll => Ok(!fifo::readable(slot.host.as_fd(), 0)?),
        Signal::Fionread => Ok(fifo::fionread(slot.host.as_fd())? == 0),
    }
}

/// Runs the death proof until it says dead, up to the deadline. Returns the number of scans when it did, else None.
fn prove_dead(kind: proof::Kind, slot: &Slot) -> Result<Option<usize>, String> {
    let target = proof::Target {
        fifo: slot.fifo.clone(),
        pgid: slot.pgid,
        cgroup: slot.cgroup.clone(),
        ignore: Vec::new(),
    };
    let deadline = Instant::now() + PROOF_DEADLINE;
    let mut scans = 0;
    loop {
        scans += 1;
        if proof::check(kind, &target)?.verdict == proof::Verdict::Dead {
            return Ok(Some(scans));
        }
        if Instant::now() >= deadline {
            return Ok(None);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// `pool ...`: runs the children to the end. Returns the number of children that did not exit 0.
pub fn run(args: &[String]) -> Result<u8, String> {
    let opts = parse(args)?;
    fifo::private_dir(&opts.dir)?;
    let mut log = Log::create(&opts.log)?;
    let mut free = opts.tokens;
    let mut reclaimed = 0;
    let mut slots: Vec<Slot> = Vec::new();
    for (index, command) in opts.children.iter().enumerate() {
        slots.push(start_child(&opts, index, command)?);
        log.event("start", Some(index), free, &slots, "")?;
    }
    let mut next = 0;
    while slots.iter().any(|s| s.state == State::Live) {
        for index in 0..slots.len() {
            if slots[index].state != State::Live {
                continue;
            }
            let Some(status) = slots[index]
                .child
                .try_wait()
                .map_err(|e| format!("wait child {index}: {e}"))?
            else {
                continue;
            };
            slots[index].failed = !status.success();
            let code = status.code().map_or_else(|| "signal".to_string(), |c| c.to_string());
            log.event("exit", Some(index), free, &slots, &format!("code={code}"))?;
            match prove_dead(opts.proof, &slots[index])? {
                Some(scans) => {
                    let credit = slots[index].lent;
                    free += credit;
                    reclaimed += credit;
                    slots[index].lent = 0;
                    slots[index].state = State::Reclaimed;
                    let _ = std::fs::remove_file(&slots[index].fifo);
                    let detail = format!("proof={} scans={scans} credited={credit}", opts.proof.name());
                    log.event("reclaim", Some(index), free, &slots, &detail)?;
                }
                None => {
                    slots[index].state = State::Quarantined;
                    let detail = format!("proof={} still alive after 2 s", opts.proof.name());
                    log.event("quarantine", Some(index), free, &slots, &detail)?;
                }
            }
        }
        for step in 0..slots.len() {
            let index = (next + step) % slots.len();
            if free == 0 {
                break;
            }
            if slots[index].state == State::Live && is_empty(&slots[index], opts.signal)? {
                (&slots[index].host)
                    .write_all(b"+")
                    .map_err(|e| format!("lend to child {index}: {e}"))?;
                free -= 1;
                slots[index].lent += 1;
                next = (index + 1) % slots.len();
                log.event("lend", Some(index), free, &slots, "")?;
            }
        }
        std::thread::sleep(opts.tick);
    }
    let lent_total: usize = slots.iter().map(|s| s.lent).sum();
    let quarantined = slots.iter().filter(|s| s.state == State::Quarantined).count();
    log.event("done", None, free, &slots, "")?;
    crate::say(&format!(
        "budget={} free={free} lent_total={lent_total} reclaimed={reclaimed} quarantined={quarantined}",
        opts.tokens
    ))?;
    let _ = std::fs::remove_dir(&opts.dir);
    let failed = slots.iter().filter(|s| s.failed).count();
    Ok(u8::try_from(failed).unwrap_or(u8::MAX))
}
