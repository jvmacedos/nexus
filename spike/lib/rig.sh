#!/bin/sh
# Rig helpers of the build-pool spike. Source this file after lib/common.sh; do not run it.
#
#   . "$here/lib/rig.sh"
#
# The rig is the Rust program in spike/jobserver/ (D-16). It builds into $SPIKE_WORK, so no target directory lands in
# the repository.

# Builds spike-jobserver offline from its own lock and prints the path of the binary. The build log stays in
# $SPIKE_WORK/logs, because cargo prints absolute paths that hold the home directory.
spike_rig_build() {
  command -v cargo >/dev/null 2>&1 || spike_die 'cargo not found'
  mkdir -p "$SPIKE_WORK/logs"
  _rb_log=$SPIKE_WORK/logs/rig-build.log
  # One target directory per OS release. The Docker work volume is shared by images with different libc versions,
  # and cargo does not rebuild a binary that its own libc cannot run.
  _rb_os=$(. /etc/os-release 2>/dev/null && printf '%s%s' "${ID:-os}" "${VERSION_ID:-}")
  _rb_target=$SPIKE_WORK/rig-target-${_rb_os:-os}
  # Run from the repository root: rust-toolchain.toml and rustfmt.toml are found from the current directory.
  if ! (cd "$SPIKE_SRC" && cargo build --release --offline --locked \
    --manifest-path "$SPIKE_SRC/spike/jobserver/Cargo.toml" --target-dir "$_rb_target") >"$_rb_log" 2>&1; then
    tail -n 20 "$_rb_log" | spike_sanitize >&2
    spike_die 'the rig build failed'
  fi
  printf '%s\n' "$_rb_target/release/spike-jobserver"
}

# Prints the `var` field of the `winner` row in DIR/protocol.csv, or nothing. Plan 03 writes that row.
spike_winner_var() {
  [ -f "$1/protocol.csv" ] || return 0
  awk -F, '$1 == "winner" { print $2; exit }' "$1/protocol.csv"
}
