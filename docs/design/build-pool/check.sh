#!/usr/bin/env bash
# Check the build pool model with TLC: the real model must pass, and each broken variant must fail with its counterexample.
#
#   docs/design/build-pool/check.sh   # from anywhere
#
# Needs Java 11 or newer (tested with OpenJDK version 25.0.5.1), curl, and sha256sum or shasum.
# The first run downloads TLA+ tools 1.7.4 into the user cache and checks its SHA-256.
# A rerun is safe: the script writes only to the cache and to a temp dir.
set -euo pipefail

version=1.7.4
sha256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
url="https://github.com/tlaplus/tlaplus/releases/download/v$version/tla2tools.jar"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/nexus-tlc"
jar="$cache/tla2tools-$version.jar"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d ' ' -f 1
  else
    echo "check.sh: sha256sum or shasum is required" >&2
    exit 1
  fi
}

if ! command -v java >/dev/null 2>&1; then
  echo "check.sh: java is required (Java 11 or newer)" >&2
  exit 1
fi

# The first line of "java -version" reads: openjdk version "25.0.5". Java 8 reads "1.8.0_392".
java_line=$(java -version 2>&1 | sed -n 1p)
java_number=$(printf '%s\n' "$java_line" | sed -nE 's/^[^"]*"([0-9]+)(\.([0-9]+))?.*/\1 \3/p')
java_major=${java_number%% *}
if [ "$java_major" = 1 ]; then
  java_major=${java_number##* }
fi
if ! [ "${java_major:-0}" -ge 11 ] 2>/dev/null; then
  echo "check.sh: unsupported Java: ${java_line:-none found}. Install Java 11 or newer." >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The jar enters the cache only after its SHA-256 matches. The download lives in the temp dir until then.
if [ ! -f "$jar" ]; then
  if ! curl -fsSL --retry 3 --connect-timeout 15 -o "$work/tla2tools.jar" "$url"; then
    echo "check.sh: could not download TLC $version" >&2
    exit 1
  fi
  got=$(sha256_of "$work/tla2tools.jar")
  if [ "$got" != "$sha256" ]; then
    echo "check.sh: the download has SHA-256 $got, not $sha256; nothing was cached" >&2
    exit 1
  fi
  mkdir -p "$cache"
  cp "$work/tla2tools.jar" "$jar.$$"
  mv "$jar.$$" "$jar"
fi

got=$(sha256_of "$jar")
if [ "$got" != "$sha256" ]; then
  echo "check.sh: $jar has SHA-256 $got, not $sha256; delete it and run again" >&2
  exit 1
fi

total=0
passed=0
failed=0

echo "java: $(java -version 2>&1 | sed -n 1p)"

# run MODULE CFG WANT LINE
# Runs TLC on MODULE with CFG.cfg. The run passes when TLC exits with WANT and the log holds LINE.
run() {
  local module=$1 cfg=$2 want=$3 line=$4 got=0
  total=$((total + 1))
  (cd "$here" && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -config "$cfg.cfg" -workers 1 -fp 0 -coverage 1 -difftrace -metadir "$work/$cfg" "$module.tla") >"$work/$cfg.log" 2>&1 || got=$?
  if [ "$got" = "$want" ] && grep -qF -- "$line" "$work/$cfg.log"; then
    echo "ok   $cfg (exit $got)"
    passed=$((passed + 1))
    if [ "$want" != 0 ]; then
      # The counterexample: from the first "Error:" line up to the coverage, the lasso end or the state count.
      # These lines hold no path and no timestamp, so they are safe to paste into a PR.
      echo "---- $cfg trace"
      awk '/^Error:/ { on = 1 }
        on && (/^The coverage statistics/ || /^Finished checking temporal properties/ || /^[0-9]+ states generated/) { exit }
        on { if ($0 == "") { blanks++ } else { for (; blanks > 0; blanks--) print ""; print } }' "$work/$cfg.log"
      echo "---- end of $cfg trace"
    fi
  else
    echo "FAIL $cfg: exit $got, want $want with '$line'"
    awk '/^[[:space:]]/ || /^(Running|Parsing|Semantic|Starting|Loading|TLC2 Version|Progress)/ {next} n < 40 {print; n++}' "$work/$cfg.log"
    failed=1
  fi
}

run BuildPool BuildPool 0 "Model checking completed. No error has been found."

# Detail lines of the real model. These use sed, which exits 0 when nothing matches.
log="$work/BuildPool.log"
tlc_version=$(sed -n '/^TLC2 Version /{p;q}' "$log")
if [ -n "$tlc_version" ]; then
  echo "     $tlc_version"
else
  echo "FAIL BuildPool: no TLC version"
  failed=1
fi
state_count=$(sed -nE '/^[0-9]+ states generated, [0-9]+ distinct/p' "$log" | sed -n '$p')
if [ -n "$state_count" ]; then
  echo "     $state_count"
else
  echo "FAIL BuildPool: no state count"
  failed=1
fi
# A coverage row reads "<Name line L, col C to line L, col C of module M>: distinct:total".
# The distinct count may be 0 for an action that ran, so only the total decides.
for action in Start Request Lend Acquire Release Trim Die Reclaim Quarantine LateRelease BudgetDown BudgetUp; do
  count=$(sed -nE "s/^<$action line .*>: [0-9]+:([0-9]+).*/\1/p" "$log" | sed -n '$p')
  count=${count:-0}
  echo "     $action ran $count times"
  if [ "$count" -eq 0 ]; then
    echo "FAIL $action never ran"
    failed=1
  fi
done

# Each variant sets Bug to one broken rule and lists one check. The exit code and the TLC line must both match,
# so a parse error (exit 150) or a wrong check never counts as an expected failure.
run BuildPool NoReclaim 13 "Temporal properties were violated."
run BuildPool EarlyReclaim 12 "Invariant Safety is violated."
run BuildPool LateRelease 12 "Invariant Conservation is violated."
run BuildPool IgnoreBudget 12 "Invariant Safety is violated."
run BuildPool UnfairRelease 13 "Temporal properties were violated."
run BuildPool OverBudget 12 "Invariant NeverOverBudget is violated."
run Trace Trace 12 "Invariant TraceUnfinished is violated."

echo "check.sh: $passed of $total runs as expected"
if [ "$failed" -ne 0 ]; then
  echo "check.sh: FAIL"
  exit 1
fi
