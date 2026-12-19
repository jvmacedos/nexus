#!/bin/sh
# Fixture workspace of the protocol stage. Source this file; do not run it.
#
#   . "$here/lib/fixture.sh"
#
# The fixture has no external dependency. Each leaf runs a build script that sleeps one second, so the overlap of
# build-script runs shows how many job slots cargo used.

# spike_fixture DIR N
# Writes a workspace with N leaf crates, leaf1 to leafN, and a `top` crate that depends on all of them. Each leaf
# build script appends `start <unix ns> <crate>` to the file named by SPIKE_TRACE, sleeps 1 s, then appends
# `end <unix ns> <crate>`. Without SPIKE_TRACE the script only sleeps.
spike_fixture() {
  _sf_dir=$1
  _sf_n=$2
  rm -rf "${_sf_dir:?}"
  mkdir -p "$_sf_dir/top/src"
  _sf_members='"top"'
  _sf_deps=
  _sf_i=1
  while [ "$_sf_i" -le "$_sf_n" ]; do
    mkdir -p "$_sf_dir/leaf$_sf_i/src"
    printf '[package]\nname = "leaf%s"\nversion = "0.0.0"\nedition = "2021"\nbuild = "build.rs"\n' "$_sf_i" \
      >"$_sf_dir/leaf$_sf_i/Cargo.toml"
    printf 'pub fn value() -> u64 {\n    %s\n}\n' "$_sf_i" >"$_sf_dir/leaf$_sf_i/src/lib.rs"
    cat >"$_sf_dir/leaf$_sf_i/build.rs" <<'BUILD_RS'
use std::io::Write;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

fn mark(what: &str, name: &str) {
    let Ok(path) = std::env::var("SPIKE_TRACE") else {
        return;
    };
    let ns = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path).expect("open trace");
    file.write_all(format!("{what} {ns} {name}\n").as_bytes()).expect("write trace");
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=SPIKE_TRACE");
    let name = std::env::var("CARGO_PKG_NAME").unwrap_or_default();
    mark("start", &name);
    std::thread::sleep(Duration::from_secs(1));
    mark("end", &name);
}
BUILD_RS
    _sf_members="$_sf_members, \"leaf$_sf_i\""
    _sf_deps="${_sf_deps}leaf$_sf_i = { path = \"../leaf$_sf_i\" }
"
    _sf_i=$((_sf_i + 1))
  done
  printf '[workspace]\nmembers = [%s]\nresolver = "2"\n' "$_sf_members" >"$_sf_dir/Cargo.toml"
  printf '[package]\nname = "top"\nversion = "0.0.0"\nedition = "2021"\n\n[dependencies]\n%s' "$_sf_deps" \
    >"$_sf_dir/top/Cargo.toml"
  printf 'pub fn total() -> u64 {\n    0\n}\n' >"$_sf_dir/top/src/lib.rs"
}

# spike_overlap TRACE
# Prints the largest number of build-script runs open at one time. It sorts the events by time and, at equal times,
# puts `end` before `start`, so intervals that only touch do not overlap. The sort compares the nanosecond counts as
# text digits, not as awk numbers, which lose precision at this size.
spike_overlap() {
  LC_ALL=C sort -k2,2n -k1,1 "$1" |
    awk '$1 == "start" { open++; if (open > most) most = open } $1 == "end" { open-- } END { print most + 0 }'
}
