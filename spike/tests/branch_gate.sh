#!/bin/sh
# Read-only gate for the change set of the spike branch. Run it before you commit.
#
#   sh spike/tests/branch_gate.sh
#
# Run it from the checkout root. It reads the tree and changes nothing: it stages, commits and pushes nothing, and
# it compares HEAD, the branch and the staged file list before and after (D-02). The file name does not start with
# `check_`, so selftest.sh does not run it.
#
# Checks, in this order. A failed check does not stop the later ones, so one run shows every problem.
#   1. Every changed or new path is under spike/.
#   2. .planning/ is ignored by git (D-01).
#   3. The root Cargo.toml and Cargo.lock are unchanged, and the rig is its own cargo workspace (D-16).
#   4. No file that git would add under spike/ is over 2048 KiB.
#   5. No path that git would add contains /target/.
#   6. The sensitive scan of spike/ passes.
#   7. selftest.sh passes. It runs check_jobserver.sh, which runs cargo fmt --check on the rig (R12).
#   8. R7: markdownlint-cli2 passes on spike/**/*.md. When the tool is absent, the check does not fail. The next
#      steps then start with the lint command.
#
# On success it prints the next steps for the person, then `branch_gate: OK`. It never runs those steps.
# On failure it prints each failed check with its evidence, and exits 1.
set -u

root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo 'branch_gate: FAIL not inside a git repository'
  exit 1
}
cd "$root" || exit 1

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# rustup's cargo is often on the PATH of a login shell only.
case ":$PATH:" in
  *":$HOME/.cargo/bin:"*) ;;
  *) [ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH" ;;
esac
export PATH

BRANCH=spike/build-pool
MAX_KIB=2048
fails=0

bad() {
  echo "branch_gate: $*"
  fails=$((fails + 1))
}

# Keeps the home path, the user name and the host name out of printed evidence.
sanitize() {
  if [ -f spike/lib/common.sh ]; then
    (
      . spike/lib/common.sh
      spike_sanitize
    )
  else
    cat
  fi
}

# One line that says where HEAD, the branch and the index are.
state_line() {
  printf '%s %s %s\n' "$(git rev-parse HEAD 2>/dev/null)" "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" \
    "$(git diff --cached --name-only 2>/dev/null | cksum)"
}
before="$(state_line)"

# ---- 1. every changed or new path is under spike/ --------------------------------------------------------------

check_path() {
  case $1 in
    spike/*) ;;
    *) bad "outside spike/: $1" ;;
  esac
}

git status --porcelain --untracked-files=all >"$tmp/status" 2>"$tmp/status.err" ||
  bad "git status failed: $(sanitize <"$tmp/status.err" | head -n 1)"
while IFS= read -r line; do
  path=${line#???}
  case $path in
    *' -> '*)
      check_path "${path%% -> *}"
      path=${path##* -> }
      ;;
  esac
  check_path "$path"
done <"$tmp/status"

# ---- 2. .planning/ stays out of git (D-01) ---------------------------------------------------------------------

git check-ignore -q .planning/STATE.md || bad '.planning/ is not ignored: git would add planning files (D-01)'

# ---- 3. root manifest unchanged, rig is its own workspace (D-16) -----------------------------------------------

git diff --quiet HEAD -- Cargo.toml Cargo.lock
rc=$?
if [ "$rc" -eq 1 ]; then
  bad 'the root Cargo.toml or Cargo.lock differs from HEAD'
elif [ "$rc" -ne 0 ]; then
  bad "could not compare the root Cargo.toml and Cargo.lock with HEAD (git diff exit $rc)"
fi

# Cargo reads the manifest. The gate does not grep it.
if ws_root="$(cargo metadata --offline --locked --no-deps --format-version 1 --manifest-path spike/jobserver/Cargo.toml \
  2>"$tmp/meta.err" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["workspace_root"])' 2>>"$tmp/meta.err")"; then
  case $ws_root in
    */spike/jobserver) ;;
    *) bad "the rig workspace_root does not end in spike/jobserver: $(printf '%s' "$ws_root" | sanitize)" ;;
  esac
else
  bad "cargo metadata of spike/jobserver failed: $(sanitize <"$tmp/meta.err" | head -n 3 | tr '\n' ' ')"
fi

# ---- 4 and 5. what git would add under spike/: size and target/ ------------------------------------------------

{
  git ls-files --others --exclude-standard spike
  git ls-files spike
} 2>/dev/null | LC_ALL=C sort -u >"$tmp/adds"

nfiles=0
biggest=0
biggest_path=''
while IFS= read -r f; do
  [ -n "$f" ] || continue
  nfiles=$((nfiles + 1))
  case $f in
    */target/* | target/*) bad "target path: $f" ;;
  esac
  [ -f "$f" ] || continue
  bytes=$(wc -c <"$f" | tr -d ' ')
  if [ "$bytes" -gt "$biggest" ]; then
    biggest=$bytes
    biggest_path=$f
  fi
  if [ "$bytes" -gt $((MAX_KIB * 1024)) ]; then
    bad "large file: $f ($((bytes / 1024)) KiB, limit $MAX_KIB KiB)"
  fi
done <"$tmp/adds"

if [ "$nfiles" -eq 0 ]; then
  echo 'branch_gate: note: no new or changed file under spike/'
else
  echo "branch_gate: git would add $nfiles file(s) under spike/; the largest is $biggest_path ($((biggest / 1024)) KiB)"
fi

# ---- 6. sensitive scan -----------------------------------------------------------------------------------------

if python3 -I spike/r24_check.py --sensitive spike >"$tmp/sens.out" 2>&1; then
  echo "branch_gate: $(tail -n 1 "$tmp/sens.out")"
else
  bad 'sensitive scan of spike/ failed:'
  sanitize <"$tmp/sens.out" | head -n 20
fi

# ---- 7. selftest (runs check_jobserver.sh, which runs cargo fmt --check, R12) ----------------------------------

if sh spike/tests/selftest.sh >"$tmp/selftest.out" 2>&1; then
  echo "branch_gate: $(tail -n 1 "$tmp/selftest.out")"
else
  bad 'selftest failed:'
  sanitize <"$tmp/selftest.out" | tail -n 20
fi

# ---- 8. R7: markdownlint-cli2 ----------------------------------------------------------------------------------

lint_missing=0
if command -v markdownlint-cli2 >/dev/null 2>&1; then
  if markdownlint-cli2 "spike/**/*.md" >"$tmp/lint.out" 2>&1; then
    echo 'branch_gate: R7 markdownlint-cli2 passed on spike/**/*.md'
  else
    bad 'R7 markdownlint-cli2 failed:'
    sanitize <"$tmp/lint.out" | head -n 30
  fi
else
  lint_missing=1
  echo 'branch_gate: R7 not checked here: markdownlint-cli2 absent'
fi

# ---- read-only proof -------------------------------------------------------------------------------------------

after="$(state_line)"
[ "$before" = "$after" ] || bad 'HEAD, the branch or the staged files changed while the gate ran'

if [ "$fails" -ne 0 ]; then
  echo "branch_gate: FAIL $fails check(s) failed. Fix them, then run the gate again."
  exit 1
fi

# ---- next steps: printed, never run (D-02) ---------------------------------------------------------------------

echo 'branch_gate: next steps for the person. The gate runs none of them.'
step=0
if [ "$lint_missing" -eq 1 ]; then
  step=$((step + 1))
  echo "  $step. Lint the Markdown. This is the just lint-md tool (R7). Run it at the checkout root:"
  echo '       npx -y markdownlint-cli2 "spike/**/*.md"'
  echo '     Check the package page npmjs.com/package/markdownlint-cli2 first. Tell Claude about any hit before you commit.'
fi
step=$((step + 1))
current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
if [ "$current" = "$BRANCH" ]; then
  echo "  $step. Create the branch $BRANCH from the current HEAD. You are on it already, so skip this step."
elif git show-ref --verify --quiet "refs/heads/$BRANCH"; then
  echo "  $step. The branch $BRANCH exists already. Check it with git log -1 $BRANCH. Then switch to it:"
  echo "       git switch $BRANCH"
else
  echo "  $step. Create the branch $BRANCH from the current HEAD:"
  echo "       git switch -c $BRANCH"
fi
step=$((step + 1))
echo "  $step. Stage spike/ only:"
echo '       git add spike/'
step=$((step + 1))
echo "  $step. Commit with a sign-off. CONTRIBUTING.md asks for it. The subject says this is a spike and not for merge:"
echo '       git commit -s -m "spike: build-pool experiment (not for merge)"'
step=$((step + 1))
echo "  $step. Push the branch to the remote fork:"
echo "       git push fork $BRANCH"

echo 'branch_gate: OK'
