//! Test jobserver rig of the build-pool spike (D-16). Throwaway: it proves the jobserver protocol, and it is not
//! Phase 4 code.
//!
//! ```text
//! spike-jobserver serve  --fifo PATH --tokens N   own a fifo jobserver until stdin reaches EOF
//! spike-jobserver hold   --fifo PATH --take K     take K tokens and sleep until killed
//! spike-jobserver signal --dir DIR [--reps N]     poll against FIONREAD after a holder death (signal.rs)
//! spike-jobserver proof  --fifo PATH --pgid G ... four death proofs with scan times (proof.rs)
//! spike-jobserver pool   --tokens T --dir DIR ... one budget lent to child fifos by a lender (pool.rs)
//! ```
//!
//! The compiler enforces the unsafe rule: this crate root denies unsafe code, `fifo::fionread` holds the one `allow`,
//! and signal.rs, proof.rs and pool.rs start with `#![forbid(unsafe_code)]`.
#![deny(unsafe_code)]

mod fifo;
mod pool;
mod proof;
mod signal;

use std::io::{ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

/// A fifo holds 64 KiB at most. A larger pool would block the `write` that fills it.
const MAX_TOKENS: usize = 4096;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let rest = args.get(1..).unwrap_or_default();
    let result = match args.first().map(String::as_str) {
        Some("serve") => serve(rest).map(|()| 0),
        Some("hold") => hold(rest).map(|()| 0),
        Some("signal") => signal::run(rest).map(|()| 0),
        Some("proof") => proof::run(rest).map(|()| 0),
        Some("pool") => pool::run(rest),
        Some(other) => Err(format!("unknown subcommand {other}")),
        None => Err("usage: spike-jobserver serve|hold|signal|proof|pool [ARGS...]".to_string()),
    };
    match result {
        Ok(code) => ExitCode::from(code),
        Err(message) => {
            eprintln!("spike-jobserver: {message}");
            ExitCode::from(1)
        }
    }
}

/// The value after `name`, for example `--fifo PATH`.
fn flag(args: &[String], name: &str) -> Result<String, String> {
    let at = args
        .iter()
        .position(|a| a == name)
        .ok_or_else(|| format!("missing {name}"))?;
    args.get(at + 1).cloned().ok_or_else(|| format!("{name} needs a value"))
}

/// Every value after `name`, for a flag that may repeat, such as `--child`.
fn flag_all(args: &[String], name: &str) -> Vec<String> {
    args.windows(2).filter(|w| w[0] == name).map(|w| w[1].clone()).collect()
}

fn count_flag(args: &[String], name: &str) -> Result<usize, String> {
    flag(args, name)?.parse().map_err(|_| format!("{name} needs a number"))
}

/// Like `count_flag`, with a default when the flag is absent.
fn opt_count(args: &[String], name: &str, default: usize) -> Result<usize, String> {
    if args.iter().any(|a| a == name) {
        count_flag(args, name)
    } else {
        Ok(default)
    }
}

fn say(line: &str) -> Result<(), String> {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{line}")
        .and_then(|()| out.flush())
        .map_err(|e| format!("stdout: {e}"))
}

/// Owns the jobserver: a 0700 directory, a 0600 fifo and N token bytes. Returns after stdin reaches EOF, once it has
/// drained the fifo and counted what clients gave back.
fn serve(args: &[String]) -> Result<(), String> {
    let path = PathBuf::from(flag(args, "--fifo")?);
    let tokens = count_flag(args, "--tokens")?;
    if tokens > MAX_TOKENS {
        return Err(format!("--tokens is at most {MAX_TOKENS}"));
    }
    let dir = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or("--fifo needs a directory part")?;
    fifo::private_dir(dir)?;
    fifo::make_fifo(&path)?;
    let mut host = fifo::open_rdwr(&path, false)?;
    host.write_all(&vec![b'+'; tokens])
        .map_err(|e| format!("write tokens: {e}"))?;
    say("ready")?;

    let mut stdin = std::io::stdin().lock();
    let mut sink = [0u8; 256];
    loop {
        match stdin.read(&mut sink) {
            Ok(0) => break,
            Ok(_) => {}
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(format!("stdin: {e}")),
        }
    }

    let returned = drain(&path)?;
    drop(host);
    say(&format!("returned={returned} tokens={tokens}"))?;
    std::fs::remove_file(&path).map_err(|e| format!("remove {}: {e}", path.display()))
}

/// Reads the fifo with non-blocking reads until it is empty. Returns the number of bytes read.
fn drain(path: &Path) -> Result<usize, String> {
    let mut reader = fifo::open_rdwr(path, true)?;
    let mut buf = [0u8; 4096];
    let mut total = 0;
    loop {
        match reader.read(&mut buf) {
            Ok(0) => return Ok(total),
            Ok(n) => total += n,
            Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(total),
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) => return Err(format!("drain: {e}")),
        }
    }
}

/// Takes K tokens with a blocking read, says so, and sleeps until a signal kills it.
fn hold(args: &[String]) -> Result<(), String> {
    let path = PathBuf::from(flag(args, "--fifo")?);
    let take = count_flag(args, "--take")?;
    let mut client = fifo::open_rdwr(&path, false)?;
    let mut taken = vec![0u8; take];
    client.read_exact(&mut taken).map_err(|e| format!("read tokens: {e}"))?;
    say(&format!("held {take} pid={}", std::process::id()))?;
    loop {
        std::thread::sleep(Duration::from_secs(3600));
    }
}
