#![forbid(unsafe_code)]
//! Demand signal of the rig (D-20): does a lender see an empty child fifo correctly after a holder died?
//!
//! ```text
//! spike-jobserver signal --dir DIR [--reps 20]
//! ```
//!
//! Two methods read the fifo: `poll` (readable or not) and `fionread` (a byte count). Two host variants own the fifo:
//! `rdwr` (one read-write fd) and `split` (one read fd and one write fd). Each variant runs five steps, in order:
//! write 4 bytes, a holder takes 2, that holder gets SIGKILL, a second holder takes the last 2, that holder gets
//! SIGKILL. The byte count after each step is known, because a holder reads exactly what it says.
//!
//! Printed rows are `method,variant,case,expected,reported,correct,latency_ms`. Latency rows follow: a reader takes the
//! last byte at a spread of moments, and the host loops on one method at a 50 ms and a 1 ms tick until it sees the
//! fifo empty. The reader is a thread, because the question is how late the host notices, not how fast a process starts.

use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use crate::fifo;

#[derive(Clone, Copy)]
enum Variant {
    Rdwr,
    Split,
}

impl Variant {
    fn name(self) -> &'static str {
        match self {
            Self::Rdwr => "rdwr",
            Self::Split => "split",
        }
    }
}

#[derive(Clone, Copy)]
enum Method {
    Poll,
    Fionread,
}

impl Method {
    fn name(self) -> &'static str {
        match self {
            Self::Poll => "poll",
            Self::Fionread => "fionread",
        }
    }
}

/// The host side of one fifo.
struct Host {
    reader: File,
    writer: Option<File>,
}

impl Host {
    fn open(path: &Path, variant: Variant) -> Result<Self, String> {
        match variant {
            Variant::Rdwr => Ok(Self {
                reader: fifo::open_rdwr(path, true)?,
                writer: None,
            }),
            Variant::Split => {
                let reader = OpenOptions::new()
                    .read(true)
                    .custom_flags(nix::libc::O_NONBLOCK)
                    .open(path)
                    .map_err(|e| format!("open {} for reading: {e}", path.display()))?;
                let writer = OpenOptions::new()
                    .write(true)
                    .open(path)
                    .map_err(|e| format!("open {} for writing: {e}", path.display()))?;
                Ok(Self {
                    reader,
                    writer: Some(writer),
                })
            }
        }
    }

    fn put(&self, bytes: &[u8]) -> Result<(), String> {
        let mut file = self.writer.as_ref().unwrap_or(&self.reader);
        file.write_all(bytes).map_err(|e| format!("write tokens: {e}"))
    }

    fn count(&self) -> Result<usize, String> {
        fifo::fionread(self.reader.as_fd())
    }

    /// True when the method says the fifo is empty.
    fn empty(&self, method: Method) -> Result<bool, String> {
        match method {
            Method::Poll => Ok(!fifo::readable(self.reader.as_fd(), 0)?),
            Method::Fionread => Ok(self.count()? == 0),
        }
    }
}

/// Starts `hold --take N` on the fifo and waits until it says it holds the tokens.
fn start_holder(path: &Path, take: usize) -> Result<Child, String> {
    let me = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let mut child = Command::new(me)
        .arg("hold")
        .arg("--fifo")
        .arg(path)
        .arg("--take")
        .arg(take.to_string())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("spawn holder: {e}"))?;
    let stdout = child.stdout.take().ok_or("holder has no stdout")?;
    let mut line = String::new();
    BufReader::new(stdout)
        .read_line(&mut line)
        .map_err(|e| format!("holder output: {e}"))?;
    if !line.starts_with("held ") {
        let _ = child.kill();
        let _ = child.wait();
        return Err(format!("holder did not take {take} bytes: {line:?}"));
    }
    Ok(child)
}

fn kill_holder(mut child: Child) -> Result<(), String> {
    child.kill().map_err(|e| format!("kill holder: {e}"))?;
    child.wait().map(|_| ()).map_err(|e| format!("wait holder: {e}"))
}

/// Prints the `fionread` row and the `poll` row for one step. `truth` is the byte count that must be in the fifo.
fn observe(host: &Host, variant: Variant, case: &str, truth: usize) -> Result<(), String> {
    let count = host.count()?;
    let state = fifo::poll_state(host.reader.as_fd(), 0)?;
    let want_data = truth > 0;
    let mut reported = state.input.to_string();
    if state.hangup {
        reported.push_str("+hup");
    }
    if state.error {
        reported.push_str("+err");
    }
    let poll_ok = state.input == want_data && !state.hangup && !state.error;
    let variant = variant.name();
    crate::say(&format!(
        "fionread,{variant},{case},{truth},{count},{},na",
        yes(count == truth)
    ))?;
    crate::say(&format!(
        "poll,{variant},{case},{want_data},{reported},{},na",
        yes(poll_ok)
    ))
}

fn yes(ok: bool) -> &'static str {
    if ok { "yes" } else { "no" }
}

/// The five steps of one host variant.
fn steps(dir: &Path, variant: Variant) -> Result<(), String> {
    let path = dir.join(format!("fifo-{}", variant.name()));
    fifo::make_fifo(&path)?;
    let host = Host::open(&path, variant)?;
    host.put(b"++++")?;
    observe(&host, variant, "written", 4)?;
    let first = start_holder(&path, 2)?;
    observe(&host, variant, "taken2", 2)?;
    kill_holder(first)?;
    observe(&host, variant, "holder1_dead", 2)?;
    let second = start_holder(&path, 2)?;
    observe(&host, variant, "taken_all", 0)?;
    kill_holder(second)?;
    observe(&host, variant, "holder2_dead", 0)?;
    drop(host);
    std::fs::remove_file(&path).map_err(|e| format!("remove {}: {e}", path.display()))
}

/// One latency sample in milliseconds: the time from the start of the reader's read to the moment the host sees the
/// fifo empty. `rep` spreads the read over the tick, so the samples do not all land on the same phase.
fn sample(path: &Path, method: Method, tick: Duration, rep: usize) -> Result<f64, String> {
    let host = Host::open(path, Variant::Rdwr)?;
    host.put(b"+")?;
    let base = Instant::now();
    let read_at = Arc::new(AtomicU64::new(0));
    let reader_path = path.to_path_buf();
    let stamp = Arc::clone(&read_at);
    let spread = u64::try_from(tick.as_micros()).unwrap_or(1).max(1);
    let delay = Duration::from_micros(2_000 + (u64::try_from(rep).unwrap_or(0) * 7_919) % spread);
    let reader = std::thread::spawn(move || -> Result<(), String> {
        let mut file = fifo::open_rdwr(&reader_path, false)?;
        std::thread::sleep(delay);
        stamp.store(
            u64::try_from(base.elapsed().as_nanos()).unwrap_or(u64::MAX),
            Ordering::Release,
        );
        let mut one = [0u8; 1];
        file.read_exact(&mut one).map_err(|e| format!("reader: {e}"))
    });
    let seen_at = loop {
        if host.empty(method)? {
            break base.elapsed();
        }
        if base.elapsed() > Duration::from_secs(5) {
            return Err("the host never saw the fifo empty".to_string());
        }
        std::thread::sleep(tick);
    };
    reader.join().map_err(|_| "reader thread panicked".to_string())??;
    let started = Duration::from_nanos(read_at.load(Ordering::Acquire));
    Ok(seen_at.saturating_sub(started).as_secs_f64() * 1000.0)
}

fn latency(dir: &Path, reps: usize) -> Result<(), String> {
    let path = dir.join("fifo-latency");
    fifo::make_fifo(&path)?;
    for method in [Method::Poll, Method::Fionread] {
        for tick_ms in [50u64, 1] {
            let mut times = Vec::with_capacity(reps);
            for rep in 0..reps {
                times.push(sample(&path, method, Duration::from_millis(tick_ms), rep)?);
            }
            times.sort_by(f64::total_cmp);
            let median = times[times.len() / 2];
            let p90 = times[(times.len() * 9).div_ceil(10) - 1];
            for (what, value) in [("median", median), ("p90", p90)] {
                crate::say(&format!(
                    "{},rdwr,latency_tick{tick_ms}_{what},empty,empty,yes,{value:.2}",
                    method.name()
                ))?;
            }
        }
    }
    std::fs::remove_file(&path).map_err(|e| format!("remove {}: {e}", path.display()))
}

/// `signal --dir DIR [--reps 20]`.
pub fn run(args: &[String]) -> Result<(), String> {
    let dir = PathBuf::from(crate::flag(args, "--dir")?);
    let reps = crate::opt_count(args, "--reps", 20)?;
    if reps == 0 {
        return Err("--reps must be at least 1".to_string());
    }
    fifo::private_dir(&dir)?;
    for variant in [Variant::Rdwr, Variant::Split] {
        steps(&dir, variant)?;
    }
    latency(&dir, reps)
}
