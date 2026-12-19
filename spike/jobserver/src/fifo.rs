//! Fifo helpers of the rig: a private directory, a fifo, one open call, `poll` and the one FIONREAD call.

use std::fs::{DirBuilder, File, OpenOptions};
use std::io::ErrorKind;
use std::os::fd::{AsRawFd, BorrowedFd};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;

use nix::poll::{PollFd, PollFlags, PollTimeout, poll};
use nix::sys::stat::Mode;

/// Creates `path` with mode 0700. A directory that exists must have no group or other bits.
pub fn private_dir(path: &Path) -> Result<(), String> {
    match DirBuilder::new().mode(0o700).create(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == ErrorKind::AlreadyExists => {
            let meta = std::fs::metadata(path).map_err(|e| format!("stat {}: {e}", path.display()))?;
            let mode = meta.mode() & 0o777;
            if !meta.is_dir() || mode & 0o077 != 0 {
                return Err(format!(
                    "{} exists and is not a private directory (mode {mode:o})",
                    path.display()
                ));
            }
            Ok(())
        }
        Err(e) => Err(format!("mkdir {}: {e}", path.display())),
    }
}

/// Creates a fifo with mode 0600.
pub fn make_fifo(path: &Path) -> Result<(), String> {
    nix::unistd::mkfifo(path, Mode::S_IRUSR | Mode::S_IWUSR).map_err(|e| format!("mkfifo {}: {e}", path.display()))
}

/// Opens the fifo read and write. A read-write open of a fifo does not block. `nonblocking` adds O_NONBLOCK.
pub fn open_rdwr(path: &Path, nonblocking: bool) -> Result<File, String> {
    let mut options = OpenOptions::new();
    options.read(true).write(true);
    if nonblocking {
        options.custom_flags(nix::libc::O_NONBLOCK);
    }
    options.open(path).map_err(|e| format!("open {}: {e}", path.display()))
}

/// What `poll` reports for one fd: data to read, and the two flags that would make a "no data" answer unsafe to trust.
#[derive(Clone, Copy, Debug)]
pub struct PollState {
    pub input: bool,
    pub hangup: bool,
    pub error: bool,
}

/// Polls `fd` for input within `timeout_ms` and reports the flags that came back.
pub fn poll_state(fd: BorrowedFd<'_>, timeout_ms: u16) -> Result<PollState, String> {
    let mut fds = [PollFd::new(fd, PollFlags::POLLIN)];
    poll(&mut fds, PollTimeout::from(timeout_ms)).map_err(|e| format!("poll: {e}"))?;
    let revents = fds[0].revents().unwrap_or(PollFlags::empty());
    Ok(PollState {
        input: revents.contains(PollFlags::POLLIN),
        hangup: revents.contains(PollFlags::POLLHUP),
        error: revents.contains(PollFlags::POLLERR),
    })
}

/// True when `fd` has data to read within `timeout_ms`.
pub fn readable(fd: BorrowedFd<'_>, timeout_ms: u16) -> Result<bool, String> {
    Ok(poll_state(fd, timeout_ms)?.input)
}

/// The number of bytes in the fifo that a read would return now.
///
/// This is the only unsafe code in the rig. FIONREAD through nix is an ioctl, and nix wraps every ioctl in an unsafe
/// function. Phase 4 forbids unsafe code and adds no dependency, so it needs this call only if the spike shows that
/// `poll` is too coarse.
#[allow(unsafe_code)]
pub fn fionread(fd: BorrowedFd<'_>) -> Result<usize, String> {
    nix::ioctl_read_bad!(raw_fionread, nix::libc::FIONREAD, nix::libc::c_int);
    let mut count: nix::libc::c_int = 0;
    // SAFETY: `count` is a valid c_int that outlives the call, and `fd` is open for the whole call.
    unsafe { raw_fionread(fd.as_raw_fd(), &mut count) }.map_err(|e| format!("ioctl FIONREAD: {e}"))?;
    Ok(usize::try_from(count).unwrap_or(0))
}
