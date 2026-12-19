#!/bin/sh
# Runs one stage of the build-pool spike in a fresh container, under the cloud machine's CPU count (D-03, D-06).
#
#   sh spike/docker/local.sh [--image heavy|make43|make44] [--label LABEL] [--limit] [--] STAGE [ARGS...]
#
#   --image  heavy (default, Rust 1.97 on bookworm), make43 (ubuntu:24.04, GNU make 4.3) or make44 (debian:trixie)
#   --label  the results label (default docker-IMAGE); the results go to spike/results/LABEL
#   --limit  add a memory limit with no swap: SPIKE_LIMIT_BYTES, or the MemTotal of `docker info` minus 1 GiB (D-03)
#
# One container per call, so each scoped run gets a fresh cgroup. The checkout is mounted read-only, and only
# spike/results is writable. The caller's exported SPIKE_* variables go into the container, except SPIKE_OUT and
# SPIKE_SRC, which run.sh sets inside it. A missing image is built first, and the digest of each base image goes to
# spike/results/docker/images.csv. After the run, the results are chowned back to the person.
#
# The first run fetches the crates of the rig (cargo fetch --locked) into the docker volume nexus-spike-cargo, because
# the stages build offline. A workload with more crates needs its own fetch.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

die() {
  printf 'spike: %s\n' "$*" >&2
  exit 1
}

image=heavy
label=
limit=no
while [ $# -gt 0 ]; do
  case $1 in
    --image)
      [ $# -ge 2 ] || die '--image needs a value'
      image=$2
      shift 2
      ;;
    --label)
      [ $# -ge 2 ] || die '--label needs a value'
      label=$2
      shift 2
      ;;
    --limit)
      limit=yes
      shift
      ;;
    --)
      shift
      break
      ;;
    -*) die "unknown option $1" ;;
    *) break ;;
  esac
done
[ $# -ge 1 ] || die 'usage: sh spike/docker/local.sh [--image heavy|make43|make44] [--label LABEL] [--limit] [--] STAGE [ARGS...]'
[ -n "$label" ] || label="docker-$image"
command -v docker >/dev/null 2>&1 || die 'docker not found'

case $image in
  heavy) tag=nexus-spike:heavy ;;
  make43) tag=nexus-spike:make43 ;;
  make44) tag=nexus-spike:make44 ;;
  *) die "unknown image $image (heavy, make43 or make44)" ;;
esac

# record_digest BASE: appends the digest of a base image to images.csv, once per image.
record_digest() {
  _rd_file=$repo/spike/results/docker/images.csv
  mkdir -p "$repo/spike/results/docker"
  [ -f "$_rd_file" ] || printf 'image,digest,recorded\n' >"$_rd_file"
  if grep -q "^$1," "$_rd_file"; then
    return 0
  fi
  _rd_digest=$(docker image inspect --format '{{index .RepoDigests 0}}' "$1" 2>/dev/null || true)
  [ -n "$_rd_digest" ] || die "no digest for $1: the base image was not pulled"
  printf '%s,%s,%s\n' "$1" "$_rd_digest" "$(date -u +%Y-%m-%d)" >>"$_rd_file"
}

# pull_base BASE: pulls a base image that is not local yet, so that its digest is known. A build alone does not keep
# the base image in the local store.
pull_base() {
  docker image inspect "$1" >/dev/null 2>&1 || docker pull "$1"
}

# ensure_image NAME: builds heavy, make43 or make44 when it is missing, and records the base digest.
ensure_image() {
  case $1 in
    heavy)
      pull_base rust:1.97-bookworm
      docker image inspect nexus-spike:heavy >/dev/null 2>&1 ||
        docker build -f "$here/Dockerfile" -t nexus-spike:heavy "$here"
      record_digest rust:1.97-bookworm
      ;;
    make43 | make44)
      ensure_image heavy
      if [ "$1" = make43 ]; then
        _ei_base=ubuntu:24.04
      else
        _ei_base=debian:trixie
      fi
      pull_base "$_ei_base"
      docker image inspect "nexus-spike:$1" >/dev/null 2>&1 ||
        docker build -f "$here/Dockerfile.make" --build-arg "BASE=$_ei_base" -t "nexus-spike:$1" "$here"
      record_digest "$_ei_base"
      ;;
  esac
}

ensure_image "$image"

# The rig builds offline in the container, so its crates must be in the registry volume.
if ! docker run --rm -v nexus-spike-cargo:/usr/local/cargo/registry "$tag" test -f /usr/local/cargo/registry/.spike-rig-fetched; then
  docker run --rm -v "$repo:/src:ro" -v nexus-spike-cargo:/usr/local/cargo/registry -w /src "$tag" \
    sh -c 'cargo fetch --locked --manifest-path spike/jobserver/Cargo.toml && touch /usr/local/cargo/registry/.spike-rig-fetched'
fi

# Every other exported SPIKE_* variable goes in by name. The names hold no spaces, so the list splits on purpose.
fwd=
for name in $(env | awk -F= '/^SPIKE_[A-Za-z0-9_]*=/ { print $1 }'); do
  case $name in
    SPIKE_OUT | SPIKE_SRC | SPIKE_LABEL | SPIKE_WORK | SPIKE_SCOPE) ;;
    SPIKE_LIMIT_BYTES) [ "$limit" = yes ] || fwd="$fwd -e $name" ;;
    *) fwd="$fwd -e $name" ;;
  esac
done

mem=
if [ "$limit" = yes ]; then
  if [ -n "${SPIKE_LIMIT_BYTES:-}" ]; then
    bytes=$SPIKE_LIMIT_BYTES
  else
    total=$(docker info --format '{{.MemTotal}}')
    bytes=$((total - 1073741824))
  fi
  mem="--memory=$bytes --memory-swap=$bytes -e SPIKE_LIMIT_BYTES=$bytes"
fi

name="spike-$label-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' INT TERM
rc=0
# shellcheck disable=SC2086
docker run --rm --name "$name" --cpus=4 --cpuset-cpus=0-3 $mem \
  -e SPIKE_SCOPE=container -e "SPIKE_LABEL=$label" -e SPIKE_WORK=/work $fwd \
  -v "$repo:/src:ro" -v "$repo/spike/results:/src/spike/results" \
  -v nexus-spike-cargo:/usr/local/cargo/registry -v nexus-spike-work:/work -w /src \
  "$tag" sh spike/run.sh "$@" || rc=$?

# The container ran as root: give the results back to the person.
docker run --rm -v "$repo/spike/results:/r" nexus-spike:heavy chown -R "$(id -u):$(id -g)" /r
exit "$rc"
