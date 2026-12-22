#!/usr/bin/env bats
# dep-guard-chain.bats — integration tests for the Layer 2/3 guard composition.
#
# These tests drive the real helper chain (extract-deps + diff-touches-lockfile
# + classify-touched-paths) against canned diff fixtures and assert the values
# the workflow guard keys on: DEPS_TSV (extracted dep rows), TOUCHED_PATHS
# (dependency-relevant files in the diff), and UNSUPPORTED_PATHS (the subset
# extract-deps cannot parse).
#
# Workflow YAML execution is not exercised here; tests/guard-shape.bats guards
# the YAML control flow statically.

setup() {
  FIXTURES="tests/fixtures/dep-guard-chain"
}

# Extract a sentinel-delimited block from a workflow `run: |` body and strip the
# 10-space YAML indent, leaving plain bash. Mirrors extract_guard_block in
# tests/guard-runtime.bats.
extract_named_block() {
  local yaml="$1" name="$2"
  awk -v n="$name" '
    $0 ~ ("# --- BEGIN " n " ---") {flag=1; next}
    $0 ~ ("# --- END " n " ---")   {exit}
    flag {print}
  ' "$yaml" | sed -E 's/^          //'
}
WF=.github/workflows/dependency-safety.yml
NPMFX=tests/fixtures/npm-bump-extract

# Helper: run the chain on a fixture file and export the three intermediate
# values into the test's environment.
run_chain() {
  local fixture="$1"
  DEPS_TSV=$(bash scripts/extract-deps.sh < "$fixture" || true)
  TOUCHED_PATHS=$(bash scripts/diff-touches-lockfile.sh < "$fixture" 2>/dev/null || true)
  UNSUPPORTED_PATHS=$(printf '%s\n' "$TOUCHED_PATHS" | bash scripts/classify-touched-paths.sh 2>/dev/null || true)
}

@test "issue #62 repro: uv.lock + package-lock.json — DEPS_TSV non-empty, UNSUPPORTED contains package-lock.json" {
  run_chain "$FIXTURES/uv-and-package-lock.diff"
  # DEPS_TSV has the uv.lock row (mypy 1.20.1 pypi).
  [ -n "$DEPS_TSV" ]
  [[ "$DEPS_TSV" == *"mypy"* ]]
  # TOUCHED_PATHS includes both files.
  [[ "$TOUCHED_PATHS" == *"uv.lock"* ]]
  [[ "$TOUCHED_PATHS" == *"package-lock.json"* ]]
  # UNSUPPORTED_PATHS contains ONLY package-lock.json.
  [ "$UNSUPPORTED_PATHS" = "package-lock.json" ]
}

@test "issue #52 preserved: uv.lock parser miss — DEPS_TSV empty, TOUCHED=uv.lock, UNSUPPORTED empty" {
  run_chain "$FIXTURES/uv-lock-parser-miss.diff"
  [ -z "$DEPS_TSV" ]
  [ "$TOUCHED_PATHS" = "uv.lock" ]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "requirements.txt standard bump — DEPS_TSV non-empty, UNSUPPORTED empty" {
  run_chain "$FIXTURES/requirements-bump.diff"
  [ -n "$DEPS_TSV" ]
  [[ "$DEPS_TSV" == *"requests"* ]]
  [ "$TOUCHED_PATHS" = "requirements.txt" ]
  [ -z "$UNSUPPORTED_PATHS" ]
}

# Mirrors the workflow composition block from §4.3 of the spec, including
# the CLEARED_PYPROJECT subtraction and the EFFECTIVE_TOUCHED computation.
run_chain_with_pyproject() {
  local fixture="$1"
  local diff_content
  diff_content=$(cat "$fixture")

  # Note: extract-deps is invoked here without error suppression to match the
  # workflow's behavior — its failures should surface. The new helper is
  # guarded with `2>/dev/null || true` because exit-2 on malformed input is
  # informational at the integration layer.
  EXTRACTED=$(printf '%s' "$diff_content" | bash scripts/extract-deps.sh)
  PYPROJECT_DEPS=$(printf '%s' "$diff_content" | bash scripts/pyproject-bump-extract.sh --mode=deps 2>/dev/null || true)
  DEPS_TSV=$(printf '%s\n%s\n' "$EXTRACTED" "$PYPROJECT_DEPS" | sed '/^$/d' | sort -u)

  TOUCHED_PATHS=$(printf '%s' "$diff_content" | bash scripts/diff-touches-lockfile.sh 2>/dev/null || true)
  BASE_UNSUPPORTED=$(printf '%s\n' "$TOUCHED_PATHS" | bash scripts/classify-touched-paths.sh 2>/dev/null || true)
  CLEARED_PYPROJECT=$(printf '%s' "$diff_content" | bash scripts/pyproject-bump-extract.sh --mode=cleared-paths 2>/dev/null || true)

  UNSUPPORTED_PATHS="$BASE_UNSUPPORTED"
  EFFECTIVE_TOUCHED="$TOUCHED_PATHS"
  if [ -n "$(printf '%s\n' "$CLEARED_PYPROJECT" | sed '/^$/d')" ]; then
    local cleared_file
    cleared_file=$(mktemp "${TMPDIR:-/tmp}/cleared-pyproject-paths.XXXXXX")
    printf '%s\n' "$CLEARED_PYPROJECT" | sed '/^$/d' | sort -u > "$cleared_file"
    UNSUPPORTED_PATHS=$(printf '%s\n' "$BASE_UNSUPPORTED" | sed '/^$/d' | grep -vFxf "$cleared_file" || true)
    EFFECTIVE_TOUCHED=$(printf '%s\n' "$TOUCHED_PATHS" | sed '/^$/d' | grep -vFxf "$cleared_file" || true)
    rm -f "$cleared_file"
  fi
}

@test "pyproject-only Poetry bump — DEPS includes requests, UNSUPPORTED empty (issue #66)" {
  run_chain_with_pyproject "$FIXTURES/pyproject-only.diff"
  [[ "$DEPS_TSV" == *"requests"* ]]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "workflow YAML uses: bump — DEPS_TSV non-empty, UNSUPPORTED empty" {
  run_chain "$FIXTURES/workflow-uses-bump.diff"
  [ -n "$DEPS_TSV" ]
  [[ "$DEPS_TSV" == *"actions/checkout"* ]]
  [ "$TOUCHED_PATHS" = ".github/workflows/ci.yml" ]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "uv pyproject + uv.lock Dependabot bump passes guard (AC1)" {
  run_chain_with_pyproject "$FIXTURES/uv-pyproject-plus-lock.diff"
  [[ "$DEPS_TSV" == *"ruff"* ]]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "poetry pyproject + poetry.lock Dependabot bump passes guard (AC2)" {
  run_chain_with_pyproject "$FIXTURES/poetry-pyproject-plus-lock.diff"
  [[ "$DEPS_TSV" == *"requests"* ]]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "pyproject-only supported bump extracts and clears" {
  run_chain_with_pyproject "$FIXTURES/uv-pyproject-only-bump.diff"
  [[ "$DEPS_TSV" == *"ruff"* ]]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "pyproject non-bump edit remains fail-loud (AC3)" {
  run_chain_with_pyproject "$FIXTURES/pyproject-add-dep.diff"
  # pyproject contributes no rows; if other helpers also produce none, DEPS is empty.
  # The critical assertion is UNSUPPORTED still contains pyproject.toml.
  [[ "$UNSUPPORTED_PATHS" == *"pyproject.toml"* ]]
}

@test "mixed: cleared pyproject + unsupported package-lock.json" {
  run_chain_with_pyproject "$FIXTURES/pyproject-bump-plus-npm.diff"
  [[ "$DEPS_TSV" == *"ruff"* ]]
  [[ "$UNSUPPORTED_PATHS" == *"package-lock.json"* ]]
}

@test "pyproject disqualifier + uv.lock bump preserves AC4 fail-loud" {
  run_chain_with_pyproject "$FIXTURES/pyproject-add-dep-plus-uvlock.diff"
  # uv.lock contributes newpkg row from extract-deps.
  [[ "$DEPS_TSV" == *"newpkg"* ]]
  # pyproject still flagged unsupported.
  [[ "$UNSUPPORTED_PATHS" == *"pyproject.toml"* ]]
}

@test "cross-helper dedup: same package in pyproject + uv.lock yields one row" {
  run_chain_with_pyproject "$FIXTURES/cross-helper-dedup.diff"
  # Count ruff rows in DEPS_TSV.
  ruff_rows=$(printf '%s\n' "$DEPS_TSV" | grep -c $'^ruff\t' || true)
  [ "$ruff_rows" -eq 1 ]
  [ -z "$UNSUPPORTED_PATHS" ]
}

@test "comment-only pyproject does NOT trip Layer 3 zero-row guard" {
  run_chain_with_pyproject "$FIXTURES/pyproject-comment-only.diff"
  [ -z "$(echo "$DEPS_TSV" | sed '/^$/d')" ]
  [ -z "$UNSUPPORTED_PATHS" ]
  [ -z "$EFFECTIVE_TOUCHED" ]
}

# ---------------------------------------------------------------------------
# Runtime coverage for the composed npm pipeline.
#
# Everything above re-implements the composition in the test harness. The cases
# below eval the REAL workflow bash, extracted from dependency-safety.yml
# between its sentinels, so a composition defect (a dropped subtraction, a
# missing conjunct, an unvalidated response) surfaces as a red test instead of
# hiding behind a parallel implementation that happens to agree.
#
# Every `[[ ... ]]` below carries an explicit `|| return 1`. bash 3.2 — the
# version this repo targets and the one macOS ships — does NOT apply `set -e`
# to a failing `[[ ]]`, so a bare mid-body `[[ ]]` assertion is a silent no-op
# locally and only turns red on CI's newer bash. `|| return 1` makes every
# assertion binding under both.
# ---------------------------------------------------------------------------

# Drive the real `npm composition` block over a fixture diff.
# $1 = fixture path, $2 = optional PR body, $3 = optional pyproject head dir
# (the `pyproject head fetch` block's output; empty = no head files).
# $4 = optional npm head dir (empty = no head files).
#
# Seeds ONLY the block's free inputs: $DIFF, $PR_BODY, $PYPROJECT_HEAD_DIR, $NPM_HEAD_DIR, and shims for the six
# helper functions the workflow step defines above the block. DEPS_TSV,
# NPM_DEPS_TSV, CLEARED_NPM, CLEARED_ALL, BASE_UNSUPPORTED, UNSUPPORTED_PATHS,
# EFFECTIVE_TOUCHED and ECO_HINT are all COMPUTED here — pre-seeding any of them
# would be dead code the block immediately overwrites. `set -u` makes the driver
# self-checking: a forgotten input aborts with `unbound variable` rather than
# letting the case pass vacuously.
run_npm_chain() {
  local fixture="$1" pr_body="${2:-}" head_dir="${3:-}" npm_head_dir="${4:-}"
  local block; block=$(extract_named_block "$WF" "npm composition")
  run bash -c "
    set -uo pipefail
    extract_deps()           { bash scripts/extract-deps.sh \"\$@\"; }
    diff_touches_lockfile()  { bash scripts/diff-touches-lockfile.sh \"\$@\"; }
    classify_touched_paths() { bash scripts/classify-touched-paths.sh \"\$@\"; }
    pyproject_bump_extract() { bash scripts/pyproject-bump-extract.sh \"\$@\"; }
    pr_body_to_deps()        { bash scripts/pr-body-to-deps.sh \"\$@\"; }
    npm_bump_extract()       { bash scripts/npm-bump-extract.sh \"\$@\"; }
    DIFF=\$(cat '$fixture')
    PR_BODY='$pr_body'
    PYPROJECT_HEAD_DIR='$head_dir'
    NPM_HEAD_DIR='$npm_head_dir'
    $block
    printf 'DEPS=[%s]\n'  \"\$DEPS_TSV\"
    printf 'UNSUP=[%s]\n' \"\$UNSUPPORTED_PATHS\"
    printf 'EFF=[%s]\n'   \"\$EFFECTIVE_TOUCHED\"
    printf 'HINT=[%s]\n'  \"\${ECO_HINT:-}\"
    printf 'REJECTION=[%s]\n' \"\$NPM_REJECTION\"
  "
}
# ECO_HINT is printed through ${ECO_HINT:-} on purpose: the workflow only
# assigns it inside `if [ -z "$DEPS_TSV" ]`, so on a clean bump it is never set
# and a bare "$ECO_HINT" would abort the case under `set -u`.

# run_npm_chain_status <fixture> — the real `npm composition` block followed by
# the real Layer 3 guard block, so GUARD_STATUS_DESC is derived from a diff end
# to end. The guard capture mirrors extract_guard_block in guard-runtime.bats.
run_npm_chain_status() {
  local fixture="$1"
  local block guard
  block=$(extract_named_block "$WF" "npm composition")
  guard=$(awk '/^[[:space:]]+# --- Layer 3:/{flag=1} flag {print} flag && /^          fi[[:space:]]*$/{exit}' "$WF" | sed -E 's/^          //')
  run bash -c "
    set -uo pipefail
    extract_deps()           { bash scripts/extract-deps.sh \"\$@\"; }
    diff_touches_lockfile()  { bash scripts/diff-touches-lockfile.sh \"\$@\"; }
    classify_touched_paths() { bash scripts/classify-touched-paths.sh \"\$@\"; }
    pyproject_bump_extract() { bash scripts/pyproject-bump-extract.sh \"\$@\"; }
    pr_body_to_deps()        { bash scripts/pr-body-to-deps.sh \"\$@\"; }
    npm_bump_extract()       { bash scripts/npm-bump-extract.sh \"\$@\"; }
    DIFF=\$(cat '$fixture')
    PR_BODY=''
    PYPROJECT_HEAD_DIR=''
    NPM_HEAD_DIR=''
    $block
    $guard
    printf 'GUARD=%s\nSTATUS<<<%s>>>\n' \"\$GUARD_TRIGGERED\" \"\$GUARD_STATUS_DESC\"
  "
}

@test "chain: npm rejection status names the rejected lockfile when its path has a backtick (issue #225)" {
  # The display string NPM_REJECTION has backticks removed, so only the raw
  # diagnostic can identify this path.
  run_npm_chain_status "$NPMFX/manifest-clean-lock-settings-backtick-path.diff"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"GUARD=true"* ]] || return 1
  [[ "$output" == *'STATUS<<<Dependency parser rejected a`b/pnpm-lock.yaml (+1 more). Manual review required.>>>'* ]] || return 1
}

@test "chain: nexus-mcp#280 pyproject + uv.lock clears with head context (issue #169)" {
  run_npm_chain "$FIXTURES/nexus-280-pyproject-plus-uvlock.diff" "" \
    tests/fixtures/pyproject-bump-extract/head/nexus-280
  [ "$status" -eq 0 ]
  [[ "$output" == *"anyio	4.15.1	pypi"* ]] || return 1
  [[ "$output" == *"ruff	0.16.8	pypi"* ]] || return 1
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
}

@test "chain: nexus-mcp#280 without head context keeps pyproject.toml unsupported" {
  run_npm_chain "$FIXTURES/nexus-280-pyproject-plus-uvlock.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"UNSUP=[pyproject.toml]"* ]] || return 1
}

@test "chain: dep-rank#271 single-line cap raise + uv.lock clears pyproject.toml (issue #224)" {
  run_npm_chain tests/fixtures/pyproject-bump-extract/dep-rank-271-cap-raise.diff "" \
    tests/fixtures/pyproject-bump-extract/head/dep-rank-271
  [ "$status" -eq 0 ]
  [[ "$output" == *"fastmcp	4.2.0	pypi"* ]] || return 1
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
}

# Drive the real `pyproject head fetch` block with a `gh` shim that serves
# fixture content for pyproject.toml and fails for everything else.
@test "pyproject head fetch: fetches head pyproject.toml, drops failed fetches (issue #169)" {
  local block; block=$(extract_named_block "$WF" "pyproject head fetch")
  local diff
  diff=$(printf '%s\n' \
    'diff --git a/pyproject.toml b/pyproject.toml' '--- a/pyproject.toml' '+++ b/pyproject.toml' \
    'diff --git a/sub/pyproject.toml b/sub/pyproject.toml' '--- a/sub/pyproject.toml' '+++ b/sub/pyproject.toml' \
    'diff --git a/uv.lock b/uv.lock' '--- a/uv.lock' '+++ b/uv.lock')
  run bash -c "
    set -euo pipefail
    diff_touches_lockfile() { bash scripts/diff-touches-lockfile.sh \"\$@\"; }
    gh() {
      case \"\$*\" in
        *'repos/o/r/contents/pyproject.toml?ref=abc123') echo 'HEAD CONTENT' ;;
        *) return 1 ;;
      esac
    }
    GH_REPO=o/r HEAD_SHA=abc123 RUNNER_TEMP='$BATS_TEST_TMPDIR'
    DIFF='$diff'
    $block
    cat \"\$PYPROJECT_HEAD_DIR/pyproject.toml\"
    [ ! -e \"\$PYPROJECT_HEAD_DIR/sub/pyproject.toml\" ] && echo 'SUB ABSENT'
    [ ! -e \"\$PYPROJECT_HEAD_DIR/uv.lock\" ] && echo 'LOCK ABSENT'
  "
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'HEAD CONTENT\nSUB ABSENT\nLOCK ABSENT')" ]
}

@test "npm head fetch: fetches touched pnpm locks only, drops failed fetches" {
  local block; block=$(extract_named_block "$WF" "npm head fetch")
  [ -n "$block" ]
  local diff
  diff=$(printf '%s\n' \
    'diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml' '--- a/pnpm-lock.yaml' '+++ b/pnpm-lock.yaml' \
    'diff --git a/examples/C#/pnpm-lock.yaml b/examples/C#/pnpm-lock.yaml' '--- a/examples/C#/pnpm-lock.yaml' '+++ b/examples/C#/pnpm-lock.yaml' \
    'diff --git a/sub/pnpm-lock.yaml b/sub/pnpm-lock.yaml' '--- a/sub/pnpm-lock.yaml' '+++ b/sub/pnpm-lock.yaml' \
    'diff --git a/package-lock.json b/package-lock.json' '--- a/package-lock.json' '+++ b/package-lock.json' \
    'diff --git a/pyproject.toml b/pyproject.toml' '--- a/pyproject.toml' '+++ b/pyproject.toml')
  run bash -c "
    set -euo pipefail
    diff_touches_lockfile() { bash scripts/diff-touches-lockfile.sh \"\$@\"; }
    gh() {
      printf '%s\n' \"\$*\" >> '$BATS_TEST_TMPDIR/requests'
      case \"\$*\" in
        *'repos/o/r/contents/pnpm-lock.yaml?ref=abc123') echo 'HEAD CONTENT' ;;
        *'repos/o/r/contents/examples/C%23/pnpm-lock.yaml?ref=abc123') echo 'NESTED CONTENT' ;;
        *) return 1 ;;
      esac
    }
    GH_REPO=o/r HEAD_SHA=abc123 RUNNER_TEMP='$BATS_TEST_TMPDIR'
    DIFF='$diff'
    $block
    cat \"\$NPM_HEAD_DIR/pnpm-lock.yaml\"
    cat \"\$NPM_HEAD_DIR/examples/C#/pnpm-lock.yaml\"
    [ ! -e \"\$NPM_HEAD_DIR/sub/pnpm-lock.yaml\" ] && echo 'SUB ABSENT'
    [ ! -e \"\$NPM_HEAD_DIR/package-lock.json\" ] && echo 'NPM LOCK ABSENT'
    [ ! -e \"\$NPM_HEAD_DIR/pyproject.toml\" ] && echo 'PYPROJECT ABSENT'
    cat '$BATS_TEST_TMPDIR/requests'
  "
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' 'HEAD CONTENT' 'NESTED CONTENT' 'SUB ABSENT' 'NPM LOCK ABSENT' 'PYPROJECT ABSENT' \
    'api -H Accept: application/vnd.github.raw repos/o/r/contents/examples/C%23/pnpm-lock.yaml?ref=abc123' \
    'api -H Accept: application/vnd.github.raw repos/o/r/contents/pnpm-lock.yaml?ref=abc123' \
    'api -H Accept: application/vnd.github.raw repos/o/r/contents/sub/pnpm-lock.yaml?ref=abc123')" ]
}

@test "chain: split pnpm entry clears with the head lockfile" {
  run_npm_chain tests/fixtures/npm-bump-extract/lock-split-added.diff "" "" \
    tests/fixtures/npm-bump-extract/head/split-added
  [ "$status" -eq 0 ]
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
  [[ "$output" == *"REJECTION=[]"* ]] || return 1
}

@test "chain: split pnpm entry without the head lockfile is still rejected" {
  run_npm_chain tests/fixtures/npm-bump-extract/lock-split-added.diff
  [ "$status" -eq 0 ]
  [[ "$output" == *'REJECTION=[`pnpm-lock.yaml: changed metadata for an unchanged package version under packages:'* ]] || return 1
}

@test "npm chain: clean bump produces tier-1 rows and clears its paths" {
  run_npm_chain "$NPMFX/manifest-and-lock-clean.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"@commitlint/cli"* ]] || return 1
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
}

@test "npm chain: disqualified manifest triggers the guard" {
  run_npm_chain "$NPMFX/manifest-postinstall.diff"
  [ "$status" -eq 0 ]
  # The helper failed closed, so nothing is cleared and both paths remain.
  [[ "$output" == *"package.json"* ]] || return 1
  [[ "$output" == *"pnpm-lock.yaml"* ]] || return 1
}

@test "npm chain: lockfile-only security update goes green" {
  run_npm_chain "$NPMFX/real-lockfile-only.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DEPS=[]"* ]] || return 1
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
}

@test "npm chain: cleared paths are subtracted from BOTH guard inputs" {
  run_npm_chain "$FIXTURES/npm-clean-plus-gemfile.diff"
  [ "$status" -eq 0 ]
  # Gemfile.lock survives in both sets; the two npm paths survive in neither.
  [[ "$output" == *"UNSUP=[Gemfile.lock]"* ]] || return 1
  [[ "$output" == *"EFF=[Gemfile.lock]"* ]] || return 1
  [[ "$output" != *"package.json"* ]] || return 1
}

@test "npm chain: body fallback is suppressed when the helper cleared paths" {
  # A PR body that WOULD yield rows if the fallback were reachable.
  run_npm_chain "$NPMFX/real-lockfile-only.diff" \
    "Bumps [lodash](https://github.com/lodash/lodash) from 4.17.20 to 4.17.21."
  [ "$status" -eq 0 ]
  # Zero rows plus a cleared lockfile is a PROVEN empty result, not missing
  # evidence — promoting PR-body prose here would contradict lockfile authority.
  [[ "$output" == *"HINT=[]"* ]] || return 1
  [[ "$output" == *"DEPS=[]"* ]] || return 1
}

# --- dep routing -------------------------------------------------------------
#
# The `dep routing` block partitions $DEPS_TSV into ACTIONS/PY_DEPS/NPM_ROWS by
# the third (ecosystem) column. NPM_ROWS is the sole producer consumed by the
# tier-1 npm scan loop below (`while IFS=$'\t' read -r PKG _npm_ver`), so this
# also pins the two-field "name<TAB>version" row shape that consumer depends
# on. ACTIONS/PY_DEPS/NPM_ROWS are all assigned fresh at the top of the block,
# so DEPS_TSV is the only free input to seed.
#
# ACTION_VERSIONS/PY_VERSIONS are declared `-A` by the real step (line ~1875,
# above this block) before it runs — that's a real precondition, not something
# this block establishes itself, so the driver declares it too. `declare -A`
# needs bash >= 4; this repo's dev tests run on macOS system bash (3.2), which
# has no associative arrays at all. The actions/pypi row NAMEs below are
# deliberately single alphanumeric words (no `/`, `-`, `.`) so that on bash 3.2
# — where `declare -A` fails and the assignment silently falls back to a
# plain indexed array — the unset-bareword-as-0 arithmetic subscript bash 3.2
# uses is at least internally consistent between write and any (unused) read,
# and never hits the "division by 0" parse error a realistic `owner/repo`
# action name would trigger. Real CI (ubuntu-latest) has bash 5, where
# `declare -A` succeeds and the arrays are genuinely associative. Either way,
# NPM_ROWS itself is a plain string variable untouched by this limitation.
run_dep_routing() {
  local tsv_file="$1"
  local block; block=$(extract_named_block "$WF" "dep routing")
  run bash -c "
    set -o pipefail
    declare -A ACTION_VERSIONS PY_VERSIONS 2>/dev/null || true
    DEPS_TSV=\$(cat '$tsv_file')
    $block
    printf 'NPM_LINES=%s\n' \"\$(printf '%s\n' \"\$NPM_ROWS\" | sed '/^\$/d' | wc -l | tr -d ' ')\"
    printf 'NPM_ROWS<<<%s>>>\n' \"\$NPM_ROWS\"
    printf 'IMAGE_COUNT=%s\n' \"\$IMAGE_COUNT\"
    printf 'IMAGE_ROWS<<<%s>>>\n' \"\$IMAGE_ROWS\"
  "
}

@test "dep routing: NPM_ROWS contains exactly the npm rows as name<TAB>version" {
  local tsv="$BATS_TEST_TMPDIR/deps.tsv"
  printf 'sampleaction\tv1\tactions\nsamplepkg\t2.0.0\tpypi\nleftpad\t1.0.0\tnpm\nlodash\t4.17.21\tnpm\n' > "$tsv"
  run_dep_routing "$tsv"
  [ "$status" -eq 0 ] || return 1
  # Exactly 2 lines: no actions/pypi bleed-through, no duplication.
  [[ "$output" == *"NPM_LINES=2"* ]] || return 1
  [[ "$output" == *$'leftpad\t1.0.0'* ]] || return 1
  [[ "$output" == *$'lodash\t4.17.21'* ]] || return 1
  [[ "$output" != *"sampleaction"* ]] || return 1
  [[ "$output" != *"samplepkg"* ]] || return 1
}

@test "dep routing: no npm rows in DEPS_TSV leaves NPM_ROWS empty" {
  local tsv="$BATS_TEST_TMPDIR/deps-no-npm.tsv"
  printf 'sampleaction\tv1\tactions\nsamplepkg\t2.0.0\tpypi\n' > "$tsv"
  run_dep_routing "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"NPM_LINES=0"* ]] || return 1
  [[ "$output" == *"NPM_ROWS<<<>>>"* ]] || return 1
}

@test "dep routing: docker rows go only to IMAGE_ROWS" {
  local tsv="$BATS_TEST_TMPDIR/deps-docker.tsv"
  printf 'sampleaction\tv1\tactions\npython\t3.13-slim\tdocker\nleftpad\t1.0.0\tnpm\n' > "$tsv"
  run_dep_routing "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"IMAGE_COUNT=1"* ]] || return 1
  [[ "$output" == *"IMAGE_ROWS<<<python"$'\t'"3.13-slim>>>"* ]] || return 1
  [[ "$output" == *"NPM_LINES=1"* ]] || return 1
  [[ "$output" == *"NPM_ROWS<<<leftpad"$'\t'"1.0.0>>>"* ]] || return 1
}

@test "dep routing: no docker rows → IMAGE_COUNT=0" {
  local tsv="$BATS_TEST_TMPDIR/deps-nodocker.tsv"
  printf 'leftpad\t1.0.0\tnpm\n' > "$tsv"
  run_dep_routing "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"IMAGE_COUNT=0"* ]] || return 1
  [[ "$output" == *"IMAGE_ROWS<<<>>>"* ]] || return 1
}

@test "dep routing: untagged image is counted" {
  local tsv="$BATS_TEST_TMPDIR/deps-untagged.tsv"
  printf 'debian\tlatest\tdocker\n' > "$tsv"
  run_dep_routing "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"IMAGE_COUNT=1"* ]] || return 1
}

# --- tier-2 sweep ----------------------------------------------------------
#
# The `tier-2 sweep` block computes TIER2_TSV and TIER2_COUNT itself, from
# $DIFF via npm_bump_extract, so those are OUTPUTS and are not seeded here
# either. The block's free inputs are $DIFF, the npm_bump_extract shim, the two
# offline fixture seams, and the five accumulators the surrounding step owns
# (OSV_TOTAL, SCAN_ERROR_COUNT, HAS_ERROR, SCAN_RESULTS, TIER2_SECTION).
#
# BOTH seams are always set so NO case can reach the network: OSV_BATCH_FIXTURE
# covers the querybatch POST, OSV_DETAIL_FIXTURE_DIR covers the per-advisory
# GET. Both mirror AGE_FIXTURE_DIR in check-release-age.sh.
#
# $1 = batch JSON, $2 = fixture diff (default: one tier-2 entry).
run_sweep() {
  local batch_json="$1"
  local fixture="${2:-$NPMFX/real-lockfile-only.diff}"
  local block; block=$(extract_named_block "$WF" "tier-2 sweep")
  printf '%s' "$batch_json" > "$BATS_TEST_TMPDIR/batch.json"
  mkdir -p "$BATS_TEST_TMPDIR/details"
  printf '{"id":"GHSA-aaaa","summary":"test advisory","database_specific":{"severity":"HIGH"}}' \
    > "$BATS_TEST_TMPDIR/details/GHSA-aaaa.json"
  run bash -c "
    set -uo pipefail
    npm_bump_extract() { bash scripts/npm-bump-extract.sh \"\$@\"; }
    NPM_HEAD_DIR=''
    DIFF=\$(cat '$fixture')
    OSV_BATCH_FIXTURE='$BATS_TEST_TMPDIR/batch.json'
    OSV_DETAIL_FIXTURE_DIR='$BATS_TEST_TMPDIR/details'
    OSV_TOTAL=0
    SCAN_ERROR_COUNT=0
    HAS_ERROR=false
    SCAN_RESULTS=''
    TIER2_SECTION=''
    $block
    printf 'ERRC=%s HAS_ERROR=%s OSV_TOTAL=%s TIER2_COUNT=%s\n' \\
      \"\$SCAN_ERROR_COUNT\" \"\$HAS_ERROR\" \"\$OSV_TOTAL\" \"\$TIER2_COUNT\"
    printf 'SECTION<<%s>>\n' \"\$TIER2_SECTION\"
    printf 'ROWS<<%s>>\n' \"\$SCAN_RESULTS\"
  "
}

@test "tier-2 sweep block extracts non-empty from the workflow" {
  # Guards the driver itself: if the sentinels are renamed or removed, every
  # sweep case below would eval an empty block and could pass vacuously.
  local block; block=$(extract_named_block "$WF" "tier-2 sweep")
  [ -n "$block" ]
  [[ "$block" == *"querybatch"* ]] || return 1
  local npm_block; npm_block=$(extract_named_block "$WF" "npm composition")
  [ -n "$npm_block" ]
  [[ "$npm_block" == *"CLEARED_NPM"* ]] || return 1
}

@test "tier-2 every extracted lockfile entry is queried" {
  # The chunk the sweep sends must cover EVERY row the extractor produced. An
  # undercount silently leaves package versions unscanned while the section
  # still reports the sweep as complete.
  run_sweep '{"results":[{},{}]}' "$NPMFX/lock-packages-added.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TIER2_COUNT=2"* ]] || return 1
  [[ "$output" == *"ERRC=0"* ]] || return 1
  [[ "$output" == *"2 new package version(s)"* ]] || return 1
}

@test "tier-2 advisory raises OSV_TOTAL and is listed in the Results rows" {
  run_sweep '{"results":[{"vulns":[{"id":"GHSA-aaaa","modified":"2026-01-01T00:00:00Z"}]}]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"OSV_TOTAL=1"* ]] || return 1
  [[ "$output" == *"ERRC=0"* ]] || return 1
  # The advisory row must name the package the hit index maps back to.
  [[ "$output" == *"ROWS<<| GHSA-aaaa | HIGH | test advisory | OSV (lockfile: \`minimist@"* ]] || return 1
  # The sweep section points at Results instead of repeating the row.
  [[ "$output" == *"advisories are listed in Results above."* ]] || return 1
  [ "$(grep -c 'GHSA-aaaa' <<< "$output")" -eq 1 ]
  # OSV_TOTAL feeds TOTAL -> ADVISORY_COUNT, which is what suppresses auto-merge.
  # That link is deliberately NOT asserted here: the verdict call sits outside
  # the `tier-2 sweep` sentinel, and tests/safety-verdict.bats already owns
  # "advisory finding only -> auto_merge_ok=false".
}

@test "tier-2 clean batch reports zero advisories without error" {
  run_sweep '{"results":[{}]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"OSV_TOTAL=0"* ]] || return 1
  [[ "$output" == *"ERRC=0"* ]] || return 1
  [[ "$output" == *"0 advisories"* ]] || return 1
}

@test "tier-2 batch request failure raises SCAN_ERROR_COUNT" {
  # Point the seam at a path that does not exist — the read fails like a curl
  # failure would.
  local block; block=$(extract_named_block "$WF" "tier-2 sweep")
  run bash -c "
    set -uo pipefail
    npm_bump_extract() { bash scripts/npm-bump-extract.sh \"\$@\"; }
    NPM_HEAD_DIR=''
    DIFF=\$(cat '$NPMFX/real-lockfile-only.diff')
    OSV_BATCH_FIXTURE='$BATS_TEST_TMPDIR/does-not-exist.json'
    OSV_DETAIL_FIXTURE_DIR='$BATS_TEST_TMPDIR/details'
    OSV_TOTAL=0; SCAN_ERROR_COUNT=0; HAS_ERROR=false; SCAN_RESULTS=''; TIER2_SECTION=''
    $block
    printf 'ERRC=%s HAS_ERROR=%s\n' \"\$SCAN_ERROR_COUNT\" \"\$HAS_ERROR\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
}

@test "tier-2 malformed batch JSON is NOT reported as zero advisories" {
  run_sweep 'this is not json'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
  [[ "$output" != *"0 advisories"* ]] || return 1
}

@test "tier-2 cardinality mismatch raises SCAN_ERROR_COUNT" {
  # Two packages queried, one result returned.
  run_sweep '{"results":[{}]}' "$NPMFX/lock-packages-added.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TIER2_COUNT=2"* ]] || return 1
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
  [[ "$output" != *"0 advisories"* ]] || return 1
}

@test "tier-2 next_page_token raises SCAN_ERROR_COUNT" {
  run_sweep '{"results":[{"next_page_token":"abc123"}]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
}

@test "tier-2 malformed result member is NOT reported as zero advisories" {
  # A non-array `vulns` must fail closed rather than degrade to "no hits".
  run_sweep '{"results":[{"vulns":"not-an-array"}]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
  [[ "$output" != *"0 advisories"* ]] || return 1
}

@test "tier-2 empty-string advisory id is NOT reported as zero advisories" {
  # `map(.id)` on [{"id":""}] yields [""], whose length is 1 (> 0), so a
  # naive "any non-empty ids array" check passes; `ids` then becomes the
  # empty string and `for vid in $ids` iterates zero times, silently
  # dropping a real advisory. Validation check 4 (previously mislabeled 5)
  # exists specifically to catch this: every vuln's `.id` must be a
  # non-empty string, not merely present.
  run_sweep '{"results":[{"vulns":[{"id":""}]}]}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"HAS_ERROR=true"* ]] || return 1
  [[ "$output" != *"0 advisories"* ]] || return 1
}

@test "tier-2 malformed advisory detail is NOT published as an empty row" {
  local block; block=$(extract_named_block "$WF" "tier-2 sweep")
  printf '%s' '{"results":[{"vulns":[{"id":"bad-detail"}]}]}' > "$BATS_TEST_TMPDIR/batch.json"
  mkdir -p "$BATS_TEST_TMPDIR/d2"
  printf 'not json' > "$BATS_TEST_TMPDIR/d2/bad-detail.json"
  run bash -c "
    set -uo pipefail
    npm_bump_extract() { bash scripts/npm-bump-extract.sh \"\$@\"; }
    NPM_HEAD_DIR=''
    DIFF=\$(cat '$NPMFX/real-lockfile-only.diff')
    OSV_BATCH_FIXTURE='$BATS_TEST_TMPDIR/batch.json'
    OSV_DETAIL_FIXTURE_DIR='$BATS_TEST_TMPDIR/d2'
    OSV_TOTAL=0; SCAN_ERROR_COUNT=0; HAS_ERROR=false; SCAN_RESULTS=''; TIER2_SECTION=''
    $block
    printf 'ERRC=%s OSV_TOTAL=%s\n' \"\$SCAN_ERROR_COUNT\" \"\$OSV_TOTAL\"
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERRC=1"* ]] || return 1
  [[ "$output" == *"OSV_TOTAL=0"* ]] || return 1
}

@test "tier-2 sweep is skipped when the diff introduces no lockfile entries" {
  # A manifest-only bump has no newly introduced lockfile versions, so the
  # sweep must not run, must not error, and must render no section.
  run_sweep '{"results":[{}]}' "$NPMFX/manifest-without-lock.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TIER2_COUNT=0"* ]] || return 1
  [[ "$output" == *"ERRC=0"* ]] || return 1
  [[ "$output" == *"SECTION<<>>"* ]] || return 1
}

# --- deps placeholder -------------------------------------------------------
#
# The `deps placeholder` block decides what "**Packages scanned:**" says when
# DEPS is empty. Its free inputs are $DEPS and $TIER2_COUNT — both assigned by
# surrounding code this block does not own, so both are seeded here.
run_deps_placeholder() {
  local deps="$1" tier2_count="$2"
  local block; block=$(extract_named_block "$WF" "deps placeholder")
  run bash -c "
    set -uo pipefail
    DEPS='$deps'
    TIER2_COUNT='$tier2_count'
    $block
    printf 'DEPS<<<%s>>>\n' \"\$DEPS\"
  "
}

@test "deps placeholder: zero tier-2 entries keeps the original no-deps message" {
  run_deps_placeholder "" "0"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DEPS<<<(no dependencies extracted from diff)>>>"* ]] || return 1
}

@test "deps placeholder: swept transitive versions point at the tier-2 section instead" {
  run_deps_placeholder "" "3"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DEPS<<<(no declared dependency changes — 3 transitive lockfile version(s) swept, see below)>>>"* ]] || return 1
  [[ "$output" != *"(no dependencies extracted from diff)"* ]] || return 1
}

@test "deps placeholder: non-empty DEPS is left untouched regardless of TIER2_COUNT" {
  run_deps_placeholder '`lodash` (4.17.21)' "5"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'DEPS<<<`lodash` (4.17.21)>>>'* ]] || return 1
}

# ---------------------------------------------------------------------------
# Task 20 — age counts split age-only failures (empty $7 reason) from
# supply-risk failures (yanked/deprecated, non-empty $7), so reporting can
# stop describing every `fail` row as "younger than Nd".
# ---------------------------------------------------------------------------

# Emit one TSV row per argument. Tabs written as \t; %b expands them.
age_tsv() {
  local row
  for row in "$@"; do printf '%b\n' "$row"; done
}

@test "age counts split age-only failures from supply-risk failures" {
  AGE_TSV=$(age_tsv 'a\t1.0.0\tnpm\t2026-04-01T00:00:00Z\t2\tfail\t' \
                    'b\t2.0.0\tnpm\t2019-01-01T00:00:00Z\t2500\tfail\tdeprecated' \
                    'c\t3.0.0\tpypi\t2019-01-01T00:00:00Z\t2500\tfail\tyanked' \
                    'd\t4.0.0\tnpm\t2020-01-01T00:00:00Z\t2000\tpass\t')
  eval "$(extract_named_block "$WF" 'age counts')"
  [ "$AGE_VIOLATION_COUNT" -eq 3 ]
  [ "$AGE_ONLY_COUNT" -eq 1 ]
  [ "$SUPPLY_RISK_COUNT" -eq 2 ]
}

@test "a deprecation-only failure yields no age-only violations" {
  AGE_TSV=$(age_tsv 'b\t2.0.0\tnpm\t2019-01-01T00:00:00Z\t2500\tfail\tdeprecated')
  eval "$(extract_named_block "$WF" 'age counts')"
  [ "$AGE_VIOLATION_COUNT" -eq 1 ]
  [ "$AGE_ONLY_COUNT" -eq 0 ]
  [ "$SUPPLY_RISK_COUNT" -eq 1 ]
}

@test "no earliest-age-compliant footer when every failure is a deprecation" {
  AGE_TSV=$(age_tsv 'b\t2.0.0\tnpm\t2019-01-01T00:00:00Z\t2500\tfail\tdeprecated')
  MINIMUM_RELEASE_AGE_DAYS=5
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [ -z "$AGE_FOOTER" ]
  [[ "$RELEASE_AGE_SECTION" == *'❌ blocked (deprecated)'* ]] || return 1
  [[ "$RELEASE_AGE_SECTION" != *'age-compliant date'* ]] || return 1
}

@test "the footer still appears when a genuine age failure is present" {
  AGE_TSV=$(age_tsv 'a\t1.0.0\tnpm\t2026-04-01T00:00:00Z\t2\tfail\t' \
                    'b\t2.0.0\tnpm\t2019-01-01T00:00:00Z\t2500\tfail\tdeprecated')
  MINIMUM_RELEASE_AGE_DAYS=5
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [[ "$AGE_FOOTER" == *'age-compliant date'* ]] || return 1
  # This 2026-04-06 date is also what MAX_FAIL_EPOCH's plain max() would produce
  # with no exclusion at all, since the deprecation row (2019) is already the
  # earlier date here. It does NOT discriminate the -z "$_reason" exclusion —
  # see "the unblock date is never pulled from a later-dated deprecation row"
  # below for the test that actually proves the exclusion is load-bearing.
  [[ "$AGE_FOOTER" == *'2026-04-06'* ]] || return 1
  [[ "$AGE_FOOTER" == *'1 package(s) below minimum'* ]] || return 1
}

@test "the unblock date is never pulled from a later-dated deprecation row" {
  # Discriminating arrangement: the deprecated row is dated AFTER the age-only
  # row. A max()-only computation (no -z "$_reason" exclusion) would seed
  # MAX_FAIL_EPOCH from the 2026-09-01 deprecation row and report 2026-09-06;
  # the exclusion must keep it seeded from the 2026-04-01 age-only row instead,
  # reporting 2026-04-06. Proven to discriminate in the report's revert/restore
  # round-trip (Task 20 review fix).
  AGE_TSV=$(age_tsv 'a\t1.0.0\tnpm\t2026-04-01T00:00:00Z\t2\tfail\t' \
                    'b\t2.0.0\tnpm\t2026-09-01T00:00:00Z\t2\tfail\tdeprecated')
  MINIMUM_RELEASE_AGE_DAYS=5
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [[ "$AGE_FOOTER" == *'2026-04-06'* ]] || return 1
  [[ "$AGE_FOOTER" != *'2026-09-06'* ]] || return 1
}

# --- Release Age section: image rows and policy-off note (issue #212) --------

@test "release age section: docker row has no v prefix and a short digest" {
  local d; d=$(printf 'e%.0s' $(seq 1 64))
  AGE_TSV=$(age_tsv "python\t3.13-slim@sha256:${d}\tdocker\t2026-04-03T08:02:05Z\t9\tpass\t")
  MINIMUM_RELEASE_AGE_DAYS=5; RELEASE_AGE_POLICY=advisory; DEPS_TSV=""
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [[ "$RELEASE_AGE_SECTION" == *'| 3.13-slim@sha256:eeeeeeeeeeee… |'* ]] || return 1
  [[ "$RELEASE_AGE_SECTION" != *'vpython'* ]] || return 1
  [[ "$RELEASE_AGE_SECTION" != *'v3.13'* ]] || return 1
  [[ "$RELEASE_AGE_SECTION" == *'build timestamp reported by its publisher'* ]] || return 1
}

@test "release age section: package rows keep the v prefix and no image footnote" {
  AGE_TSV=$(age_tsv 'lodash\t4.17.21\tnpm\t2021-02-20T00:00:00Z\t2000\tpass\t')
  MINIMUM_RELEASE_AGE_DAYS=5; RELEASE_AGE_POLICY=advisory; DEPS_TSV=""
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [[ "$RELEASE_AGE_SECTION" == *'| v4.17.21 |'* ]] || return 1
  [[ "$RELEASE_AGE_SECTION" != *'publisher'* ]] || return 1
}

@test "release age section: policy off with a pypi dependency shows the enable note" {
  AGE_TSV=""; RELEASE_AGE_POLICY=off; MINIMUM_RELEASE_AGE_DAYS=5
  DEPS_TSV=$'requests\t2.32.5\tpypi'
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  local want=$'\n### Release Age\n\nNot checked: `release_age_policy` is `off`. Set it to `advisory` or `blocking` to check the release age of packages, GitHub Actions and container images.\n'
  [ "$RELEASE_AGE_SECTION" = "$want" ]
}

@test "release age section: policy off with no dependencies stays empty" {
  AGE_TSV=""; RELEASE_AGE_POLICY=off; MINIMUM_RELEASE_AGE_DAYS=5; DEPS_TSV=""
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [ -z "$RELEASE_AGE_SECTION" ]
}

@test "release age section: advisory with empty AGE_TSV (0-day minimum) stays empty" {
  AGE_TSV=""; RELEASE_AGE_POLICY=advisory; MINIMUM_RELEASE_AGE_DAYS=0
  DEPS_TSV=$'requests\t2.32.5\tpypi'
  eval "$(extract_named_block "$WF" 'age counts')"
  eval "$(extract_named_block "$WF" 'release age section')"
  [ -z "$RELEASE_AGE_SECTION" ]
}

# --- npm rejection reason (issue #205) ---------------------------------------

@test "chain: rejected lockfile reports first reason and logs all of them" {
  run_npm_chain "$NPMFX/lock-integrity-only.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *'REJECTION=[`pnpm-lock.yaml: changed metadata for an unchanged package version under packages:: -    resolution: {integrity: sha512-AAAA==}` (+1 more, see workflow log)]'* ]] || return 1
  [[ "$output" == *'sha512-EVIL=='* ]] || return 1
}

@test "chain: deprecated-only lockfile clears with no rejection and an empty touched set" {
  run_npm_chain "$NPMFX/lock-deprecated-only-hidden.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"REJECTION=[]"* ]] || return 1
  [[ "$output" == *"UNSUP=[]"* ]] || return 1
  [[ "$output" == *"EFF=[]"* ]] || return 1
}

@test "chain: PR-supplied Markdown in a reason stays inside one code span" {
  run_npm_chain "$NPMFX/lock-reason-markdown.diff"
  [ "$status" -eq 0 ]
  local r; r=$(printf '%s\n' "$output" | grep '^REJECTION=')
  [[ "$r" == *'![p](https://example.invalid/i.png)'* ]] || return 1
  local ticks="${r//[^\`]/}"
  [ "${#ticks}" -eq 2 ]
}

@test "chain: a very long rejected line is capped in the comment but not the log" {
  local long; long=$(printf 'x%.0s' {1..500})
  cat > "$BATS_TEST_TMPDIR/long.diff" <<EOF
diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml
--- a/pnpm-lock.yaml
+++ b/pnpm-lock.yaml
@@ -1,2 +1,3 @@ packages:
   a-pkg@1.0.0:
+    engines: {node: '$long'}
EOF
  run_npm_chain "$BATS_TEST_TMPDIR/long.diff"
  [ "$status" -eq 0 ]
  local r; r=$(printf '%s\n' "$output" | grep '^REJECTION=')
  [[ "$r" != *"$long"* ]] || return 1
  [ "${#r}" -le 315 ]
  [[ "$output" == *"$long"* ]] || return 1
}

# --- deprecated section (issue #205) -----------------------------------------

# $1 = fixture diff. `set -u` makes the driver self-checking, as run_npm_chain does.
run_deprecated_section() {
  local fixture="$1"
  local block; block=$(extract_named_block "$WF" "deprecated section")
  run bash -c "
    set -uo pipefail
    npm_bump_extract() { bash scripts/npm-bump-extract.sh \"\$@\"; }
    NPM_HEAD_DIR=''
    DIFF=\$(cat '$fixture')
    $block
    printf 'SECTION<<%s>>\n' \"\$DEPRECATED_SECTION\"
  "
}

@test "deprecated section block extracts non-empty from the workflow" {
  local block; block=$(extract_named_block "$WF" "deprecated section")
  [ -n "$block" ]
}

@test "deprecated section names the package and states it does not affect the gate" {
  run_deprecated_section "$NPMFX/real-deprecated-added.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"### Deprecated packages"* ]] || return 1
  [[ "$output" == *"this does not affect the gate"* ]] || return 1
  [[ "$output" == *'- `@smithy/core@3.34.1`'* ]] || return 1
}

@test "deprecated section adds a count for hidden names" {
  run_deprecated_section "$NPMFX/lock-deprecated-hidden-key.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *'- `a-pkg@1.0.0`'* ]] || return 1
  [[ "$output" == *"- 1 more, see the lockfile diff"* ]] || return 1
}

@test "deprecated section with only hidden names does not say more" {
  run_deprecated_section "$NPMFX/lock-deprecated-only-hidden.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"- 1 package(s), see the lockfile diff"* ]] || return 1
  [[ "$output" != *"more"* ]] || return 1
}

@test "deprecated section strips backticks from package names" {
  run_deprecated_section "$NPMFX/lock-deprecated-backtick-key.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *'- `ab@1.0.0`'* ]] || return 1
}

@test "deprecated section is empty when nothing was added or the lockfile was rejected" {
  run_deprecated_section "$NPMFX/lock-deprecated-removed.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SECTION<<>>"* ]] || return 1
  run_deprecated_section "$NPMFX/lock-deprecated-with-resolution.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SECTION<<>>"* ]] || return 1
}

@test "chain: a carriage return in a rejected line cannot start a log line" {
  # The Actions runner treats a lone CR as a line break, so a CR followed by
  # `::` in the log could act as a workflow command.
  printf 'diff --git a/package.json b/package.json\n--- a/package.json\n+++ b/package.json\n@@ -1,3 +1,3 @@\n {\n+  "engines": {}\r::error::injected\n }\n' \
    > "$BATS_TEST_TMPDIR/cr-manifest.diff"
  run_npm_chain "$BATS_TEST_TMPDIR/cr-manifest.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error::injected"* ]] || return 1
  [[ "$output" != *$'\r'* ]] || return 1
}

# --- images placeholder / images line / results summary ----------------------

run_deps_placeholder_img() {
  local deps="$1" tier2_count="$2" image_count="$3"
  local block; block=$(extract_named_block "$WF" "deps placeholder")
  run bash -c "
    set -uo pipefail
    DEPS='$deps'
    TIER2_COUNT='$tier2_count'
    IMAGE_COUNT='$image_count'
    $block
    printf 'DEPS<<<%s>>> NPS=%s T1=%s\n' \"\$DEPS\" \"\$NO_PACKAGE_SCAN\" \"\${TIER1_SCANNED:-unset}\"
  "
}

@test "deps placeholder: image-only PR says images only and sets NO_PACKAGE_SCAN" {
  run_deps_placeholder_img "" "0" "1"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DEPS<<<(none — this PR changes container images only)>>> NPS=true"* ]] || return 1
}

@test "deps placeholder: package PR leaves NO_PACKAGE_SCAN=false" {
  run_deps_placeholder_img "foo 1.0, " "0" "0"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"NPS=false"* ]] || return 1
  run_deps_placeholder_img "" "3" "1"
  [[ "$output" == *"NPS=false"* ]] || return 1
}

run_images_line() {
  local rows="$1" count="$2" policy="$3"
  export IMAGE_COMPARE_TSV="${4:-}"
  local block; block=$(extract_named_block "$WF" "images line")
  run bash -c "
    set -uo pipefail
    IMAGE_ROWS=\$'$rows'
    IMAGE_COUNT='$count'
    RELEASE_AGE_POLICY='$policy'
    $block
    printf 'LINE<<<%s>>>\n' \"\$IMAGES_LINE\"
  "
}

# TSV fixtures: validated intake output (image rows, pair rows, vuln rows).
IC_OK=$'image\tpython\t3.13\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok\nvuln\tpython\t3.13\tpython\t3.12\tintroduced\tfixable\tos\tCVE-2025-1\tlibssl3\t3.0.1\t3.0.2\tHIGH\nvuln\tpython\t3.13\tpython\t3.12\tintroduced\tunfixed\tos\tCVE-2025-2\tzlib\t1.2\t-\tLOW\nvuln\tpython\t3.13\tpython\t3.12\tfixed\tfixable\tos\tCVE-2024-9\tcurl\t8.0\t8.1\tMEDIUM'
IC_ERR=$'image\tpython\t3.13\timage-compare-failure'

@test "images line: ok comparison under advisory shows platform and counts, no #214" {
  run_images_line 'python\t3.13' 1 advisory "$IC_OK"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'**Container images:** `python` (3.12 → 3.13, linux/amd64)'* ]] || return 1
  [[ "$output" == *'1 new fixable, 1 new unfixed, 1 fixed'* ]] || return 1
  [[ "$output" == *'release age checked'* ]] || return 1
  [[ "$output" != *'#214'* ]] || return 1
  [[ "$output" != *'vulnerability scan not performed'* ]] || return 1
}

@test "images line: error image says not vulnerability-checked with the reason" {
  run_images_line 'python\t3.13' 1 advisory "$IC_ERR"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'`python` (3.13)'* ]] || return 1
  [[ "$output" == *'image-compare-failure'* ]] || return 1
  [[ "$output" == *'not vulnerability-checked'* ]] || return 1
}

@test "images line: policy off keeps the release-age-not-checked clause" {
  run_images_line 'python\t3.13' 1 off "$IC_OK"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'release age not checked (`release_age_policy` is `off`)'* ]] || return 1
  [[ "$output" != *'#214'* ]] || return 1
}

@test "images line: empty when no images" {
  run_images_line '' 0 advisory ''
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"LINE<<<>>>"* ]] || return 1
}

@test "images line: backticks in PR-supplied names are stripped" {
  run_images_line 'py`x\t1`2' 1 advisory $'image\tpy`x\t1`2\thandoff-rejected'
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'`pyx` (12)'* ]] || return 1
}

run_image_section() {
  local count="$1"
  export IMAGE_COMPARE_TSV="${2:-}"
  local block; block=$(extract_named_block "$WF" "image comparison section")
  run bash -c "
    set -uo pipefail
    IMAGE_COUNT='$count'
    $block
    printf 'SECTION<<<%s>>>\n' \"\$IMAGE_COMPARISON_SECTION\"
  "
}

@test "image section: ok pair renders three lists with tables" {
  run_image_section 1 "$IC_OK"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'### Container image vulnerabilities'* ]] || return 1
  [[ "$output" == *'`python` 3.12 → 3.13 (linux/amd64)'* ]] || return 1
  [[ "$output" == *'| ID | Package | Installed | Fixed | Severity |'* ]] || return 1
  [[ "$output" == *'| CVE-2025-1 | `libssl3` | 3.0.1 | 3.0.2 | HIGH |'* ]] || return 1
  [[ "$output" == *'| CVE-2025-2 | `zlib` | 1.2 | - | LOW |'* ]] || return 1
  [[ "$output" == *'| CVE-2024-9 | `curl` | 8.0 | 8.1 | MEDIUM |'* ]] || return 1
  [[ "$output" == *'Introduced, fixable (1)'* ]] || return 1
  [[ "$output" == *'Introduced, unfixed (1)'* ]] || return 1
  [[ "$output" == *'Fixed (1)'* ]] || return 1
}

@test "image section: package cell is inline code so scoped names do not @-mention" {
  run_image_section 1 $'image\tpython\t3.13\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok\nvuln\tpython\t3.13\tpython\t3.12\tintroduced\tfixable\tlang\tGHSA-x\t@npmcli/arborist\t1.0\t1.1\tHIGH'
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'| GHSA-x | `@npmcli/arborist` | 1.0 | 1.1 | HIGH |'* ]] || return 1
}

@test "image section: rows are capped at 50 per list with an exact-count remainder line" {
  local tsv i
  tsv=$'image\tpython\t3.13\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok'
  for i in $(seq -w 1 60); do
    tsv+=$'\n'"vuln"$'\t'"python"$'\t'"3.13"$'\t'"python"$'\t'"3.12"$'\t'"introduced"$'\t'"fixable"$'\t'"os"$'\t'"CVE-2025-1$i"$'\t'"pkg$i"$'\t'"1"$'\t'"2"$'\t'"HIGH"
  done
  run_image_section 1 "$tsv"
  [ "$status" -eq 0 ] || return 1
  [ "$(printf '%s\n' "$output" | grep -c '^| CVE-2025-1')" -eq 50 ] || return 1
  [[ "$output" == *'Introduced, fixable (60)'* ]] || return 1
  [[ "$output" == *'10 more not shown'* ]] || return 1
}

@test "image section: empty lists say None and there is no details element" {
  run_image_section 1 $'image\tpython\t3.13\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok'
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'Introduced, fixable (0)'* ]] || return 1
  [[ "$output" == *'None'* ]] || return 1
  [[ "$output" != *'<details>'* ]] || return 1
  run_image_section 1 "$IC_OK"
  [[ "$output" != *'<details>'* ]] || return 1
}

@test "image section: error image renders no section" {
  run_image_section 1 "$IC_ERR"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'SECTION<<<>>>'* ]] || return 1
}

@test "image section: an ok pair of an image whose comparison failed renders no tables (R1)" {
  # python:3.13 is bumped in two Dockerfiles from different old refs; one
  # comparison succeeded, the other failed, so intake marks the image failed.
  # node:22 succeeded and must still render.
  local tsv=$'image\tpython\t3.13\ttrivy-failed\nimage\tnode\t22\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok\npair\tpython\t3.13\tpython\t3.11\tlinux/amd64\ttrivy-failed\npair\tnode\t22\tnode\t20\tlinux/amd64\tok\nvuln\tpython\t3.13\tpython\t3.12\tintroduced\tfixable\tos\tCVE-2025-7\tlibssl3\t3.0.1\t3.0.2\tHIGH\nvuln\tnode\t22\tnode\t20\tintroduced\tfixable\tlang\tGHSA-aaaa-bbbb-cccc\tpkg\t1\t2\tHIGH'
  run_image_section 2 "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" != *'CVE-2025-7'* ]] || return 1
  [[ "$output" != *'`python` 3.12'* ]] || return 1
  [[ "$output" == *'`node` 20 → 22 (linux/amd64)'* ]] || return 1
  [[ "$output" == *'GHSA-aaaa-bbbb-cccc'* ]] || return 1
}

@test "image section: only failed images renders no section (R1)" {
  local tsv=$'image\tpython\t3.13\ttrivy-failed\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok\npair\tpython\t3.13\tpython\t3.11\tlinux/amd64\ttrivy-failed\nvuln\tpython\t3.13\tpython\t3.12\tintroduced\tfixable\tos\tCVE-2025-7\tlibssl3\t3.0.1\t3.0.2\tHIGH'
  run_image_section 1 "$tsv"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'SECTION<<<>>>'* ]] || return 1
}

@test "image section: empty when IMAGE_COUNT=0" {
  run_image_section 0 ''
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *'SECTION<<<>>>'* ]] || return 1
}

@test "image section: vulnerabilities group under their own pair only" {
  local tsv=$'image\tpython\t3.13\tok\nimage\tnode\t22\tok\npair\tpython\t3.13\tpython\t3.12\tlinux/amd64\tok\npair\tnode\t22\tnode\t20\tlinux/amd64\tok\nvuln\tnode\t22\tnode\t20\tintroduced\tfixable\tlang\tGHSA-aaaa-bbbb-cccc\tpkg\t1\t2\tHIGH'
  run_image_section 2 "$tsv"
  [ "$status" -eq 0 ] || return 1
  local py node
  py=${output#*python}; py=${py%%node*}
  [[ "$py" != *GHSA-aaaa-bbbb-cccc* ]] || return 1
  [[ "$output" == *GHSA-aaaa-bbbb-cccc* ]] || return 1
}

@test "change-note symmetry: IDs in the image section extract identically for PREV_IDS and CURRENT_IDS" {
  local tsv=$'image\tnode\t22\tok\npair\tnode\t22\tnode\t20\tlinux/amd64\tok\nvuln\tnode\t22\tnode\t20\tintroduced\tfixable\tlang\tGHSA-aaaa-bbbb-cccc\tpkg\t1\t2\tHIGH'
  run_image_section 1 "$tsv"
  [ "$status" -eq 0 ] || return 1
  local section=${output#*SECTION<<<}; section=${section%>>>*}
  local scan='| GHSA-xxxx-yyyy-zzzz | HIGH | s | GHSA |'
  local body; body=$(printf '%s\n\n%s\n' "$scan" "$section")
  local prev cur
  prev=$(printf '%s\n' "$body" | sed '/<details>/,$d' | grep -oE '(GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}|PYSEC-[0-9]+-[0-9]+)' | sort -u | tr '\n' ',' | sed 's/,$//')
  cur=$(printf '%s\n%s' "$scan" "$section" | grep -oE '(GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}|PYSEC-[0-9]+-[0-9]+)' | sort -u | tr '\n' ',' | sed 's/,$//')
  [ "$prev" = "$cur" ] || return 1
  [[ "$cur" == *GHSA-aaaa-bbbb-cccc* ]] || return 1
}

run_results_summary() {
  local nps="$1" icount="$2" policy="$3" am_ok="${4:-true}"
  local block; block=$(extract_named_block "$WF" "results summary")
  run bash -c "
    set -uo pipefail
    IMAGE_FIXABLE_INTRODUCED_COUNT='${IC_FIXABLE:-0}'
    GUARD_TRIGGERED='${IC_GUARD:-false}' TOTAL='${IC_TOTAL:-0}' HAS_SAFETY_ERROR='${IC_SAFETY_ERROR:-false}' NO_PACKAGE_SCAN='$nps'
    SCAN_ERROR_COUNT='${IC_SCAN_ERRORS:-0}' IMAGE_COMPARE_ERROR_COUNT='${IC_IMAGE_ERRORS:-0}' TIER1_SCANNED='${IC_TIER1:-true}'
    IMAGE_COUNT='$icount' RELEASE_AGE_POLICY='$policy' AUTO_MERGE_OK='$am_ok'
    HAS_AGE_VIOLATION=false AGE_ONLY_COUNT=0 SUPPLY_RISK_COUNT=0
    MINIMUM_RELEASE_AGE_DAYS=7 SCAN_RESULTS='${IC_SCAN_RESULTS:-}'
    $block
    printf 'HEADER<<<%s>>>\nFOOTER<<<%s>>>\nTABLE<<<%s>>>\n' \"\$RESULTS_HEADER\" \"\$RESULTS_FOOTER\" \"\$RESULTS_TABLE\"
  "
}

@test "results table: image-only PR shows advisory sources as not applicable" {
  run_results_summary true 1 advisory
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"not applicable"* ]] || return 1
  [[ "$output" != *"0 affecting target"* ]] || return 1
  [[ "$output" == *"HEADER<<<No package dependencies to scan."* ]] || return 1
}

@test "results summary: image-only clean comparison says images were compared" {
  run_results_summary true 1 advisory
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"compared"* ]] || return 1
  [[ "$output" == *"no new fixable vulnerabilities"* ]] || return 1
  [[ "$output" != *"no vulnerability scan was performed"* ]] || return 1
}

@test "results summary: image-only PR with a new fixable vulnerability gets the advisory header" {
  IC_FIXABLE=1 run_results_summary true 1 advisory
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"HEADER<<<**0 package advisory/ies and 1 new fixable image vulnerability/ies found**"* ]] || return 1
  [[ "$output" != *"no vulnerability scan was performed"* ]] || return 1
}

@test "results summary: mixed PR, package-clean but new fixable image vuln, gets advisory header and clean table" {
  IC_FIXABLE=1 run_results_summary false 1 advisory
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"1 new fixable image vulnerability/ies found"* ]] || return 1
  [[ "$output" != *"No known exploits found"* ]] || return 1
  [[ "$output" == *"0 affecting target"* ]] || return 1
}

@test "results summary: policy off + image header names the policy" {
  run_results_summary true 2 off
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"HEADER<<<Release age not checked for 2 container image(s) — manual review required.>>>"* ]] || return 1
  [[ "$output" == *'`advisory` or `blocking`'* ]] || return 1
}

@test "results summary: package-only clean PR keeps existing header and table" {
  run_results_summary false 0 off
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"No known exploits found"* ]] || return 1
  [[ "$output" == *"0 affecting target"* ]] || return 1
}

@test "results table: no packages and no images keeps existing table" {
  run_results_summary true 0 advisory
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"0 affecting target"* ]] || return 1
  [[ "$output" != *"not applicable"* ]] || return 1
  [[ "$output" == *"HEADER<<<No known exploits found"* ]] || return 1
}

@test "results summary: downgraded AUTO_MERGE_OK footer has no \"enabled\" line" {
  run_results_summary false 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"FOOTER<<<> Ready for manual review and merge.>>>"* ]] || return 1
  [[ "$output" != *"Auto-merge enabled"* ]] || return 1
}

# --- results summary under the guard (issue #225) ----------------------------
# The guard always sets HAS_SAFETY_ERROR=true (safety-verdict.sh), so every
# guard case below sets both.

@test "results summary: guard with a clean partial scan reports the scanned subset" {
  IC_GUARD=true IC_SAFETY_ERROR=true run_results_summary false 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"| GitHub Advisory (GHSA) | 0 affecting target (extracted packages only) |"* ]] || return 1
  [[ "$output" == *"| OSV.dev | 0 affecting target (extracted packages only) |"* ]] || return 1
  [[ "$output" != *"(not scanned)"* ]] || return 1
  [[ "$output" != *"scan failed"* ]] || return 1
  [[ "$output" == *"HEADER<<<Scan incomplete — manual review required.>>>"* ]] || return 1
  [[ "$output" == *"FOOTER<<<> Some dependency changes could not be scanned — see the warning at the top of this comment. Results cover the extracted packages only.>>>"* ]] || return 1
}

@test "results summary: guard with nothing extracted still reports (not scanned)" {
  IC_GUARD=true IC_SAFETY_ERROR=true run_results_summary true 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"| GitHub Advisory (GHSA) | (not scanned) |"* ]] || return 1
  [[ "$output" == *"| OSV.dev | (not scanned) |"* ]] || return 1
  [[ "$output" != *"extracted packages only"* ]] || return 1
  [[ "$output" == *"HEADER<<<Scan incomplete — manual review required.>>>"* ]] || return 1
  [[ "$output" == *"FOOTER<<<> No packages could be scanned — see the warning at the top of this comment.>>>"* ]] || return 1
}

@test "results summary: guard with a partial scan that errored shows scan failed" {
  IC_GUARD=true IC_SAFETY_ERROR=true IC_SCAN_ERRORS=1 run_results_summary false 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"(scan failed — see logs)"* ]] || return 1
  [[ "$output" != *"0 affecting target"* ]] || return 1
  # A package-query error beside an image comparison error is still a failed scan.
  IC_GUARD=true IC_SAFETY_ERROR=true IC_SCAN_ERRORS=2 IC_IMAGE_ERRORS=1 run_results_summary false 1 advisory false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"(scan failed — see logs)"* ]] || return 1
}

@test "results summary: guard with clean packages and only an image comparison error keeps the clean rows" {
  # An unresolved FROM always counts as an image comparison error, so the
  # aggregate SCAN_ERROR_COUNT cannot decide the package rows.
  IC_GUARD=true IC_SAFETY_ERROR=true IC_SCAN_ERRORS=1 IC_IMAGE_ERRORS=1 run_results_summary false 1 advisory false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"| GitHub Advisory (GHSA) | 0 affecting target (extracted packages only) |"* ]] || return 1
  [[ "$output" == *"| OSV.dev | 0 affecting target (extracted packages only) |"* ]] || return 1
  [[ "$output" != *"scan failed"* ]] || return 1
}

@test "results summary: guard with only a clean tier-2 sweep reports GHSA as not scanned" {
  # The tier-2 sweep queries OSV only.
  IC_GUARD=true IC_SAFETY_ERROR=true IC_TIER1=false run_results_summary false 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"| GitHub Advisory (GHSA) | (not scanned) |"* ]] || return 1
  [[ "$output" == *"| OSV.dev | 0 affecting target (extracted packages only) |"* ]] || return 1
}

@test "results summary: guard with advisories in the subset keeps the advisory table" {
  IC_GUARD=true IC_SAFETY_ERROR=true IC_TOTAL=2 \
    IC_SCAN_RESULTS='| GHSA-aaaa-bbbb-cccc | high | x | GHSA |' \
    run_results_summary false 0 off false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"GHSA-aaaa-bbbb-cccc"* ]] || return 1
  [[ "$output" == *"HEADER<<<Scan incomplete — manual review required.>>>"* ]] || return 1
  [[ "$output" == *"Results cover the extracted packages only."* ]] || return 1
  [[ "$output" == *"> Also: 2 advisory/ies were found in the scanned subset — see table above."* ]] || return 1
}

# --- sweep advisories in the Results table (issue #228) ----------------------
#
# Runs the real `tier-2 sweep` block, then the real `results summary` block, so
# the count and the rows both come from the workflow.
#
# $1 = batch JSON, $2 = gate outcome, $3 = newline-terminated rows from the
# direct scan (each one counts as one GHSA advisory), $4 = fixture diff (default: one lockfile entry).
run_sweep_results() {
  local batch_json="$1" outcome="$2" direct_rows="${3:-}"
  local fixture="${4:-$NPMFX/real-lockfile-only.diff}"
  local guard=false safety_error=false age=false
  case "$outcome" in
    advisories) ;;
    blocking-age) age=true ;;
    guard) guard=true; safety_error=true ;;
    scan-error) safety_error=true ;;
    *) echo "unknown outcome: $outcome" >&2; return 1 ;;
  esac
  local sweep results
  sweep=$(extract_named_block "$WF" "tier-2 sweep")
  results=$(extract_named_block "$WF" "results summary")
  [ -n "$sweep" ] && [ -n "$results" ] || return 1
  printf '%s' "$batch_json" > "$BATS_TEST_TMPDIR/batch.json"
  mkdir -p "$BATS_TEST_TMPDIR/details"
  printf '{"id":"GHSA-aaaa","summary":"test advisory","database_specific":{"severity":"HIGH"}}' \
    > "$BATS_TEST_TMPDIR/details/GHSA-aaaa.json"
  DIRECT_ROWS="$direct_rows" run bash -c "
    set -uo pipefail
    npm_bump_extract() { bash scripts/npm-bump-extract.sh \"\$@\"; }
    NPM_HEAD_DIR=''
    DIFF=\$(cat '$fixture')
    OSV_BATCH_FIXTURE='$BATS_TEST_TMPDIR/batch.json'
    OSV_DETAIL_FIXTURE_DIR='$BATS_TEST_TMPDIR/details'
    OSV_TOTAL=0 SCAN_ERROR_COUNT=0 HAS_ERROR=false
    SCAN_RESULTS=\"\$DIRECT_ROWS\"
    GHSA_TOTAL=\$(printf '%s' \"\$SCAN_RESULTS\" | wc -l | tr -d ' ')
    $sweep
    TOTAL=\$((GHSA_TOTAL + OSV_TOTAL))
    GUARD_TRIGGERED=$guard HAS_SAFETY_ERROR=$safety_error HAS_AGE_VIOLATION=$age
    AGE_ONLY_COUNT=1 SUPPLY_RISK_COUNT=0 MINIMUM_RELEASE_AGE_DAYS=7
    RELEASE_AGE_POLICY=blocking AUTO_MERGE_OK=false
    IMAGE_COUNT=0 IMAGE_FIXABLE_INTRODUCED_COUNT=0 IMAGE_COMPARE_ERROR_COUNT=0
    NO_PACKAGE_SCAN=false TIER1_SCANNED=true
    $results
    printf 'TOTAL=%s\nFOOTER<<<%s>>>\nTABLE<<<%s>>>\nSECTION<<<%s>>>\n' \
      \"\$TOTAL\" \"\$RESULTS_FOOTER\" \"\$RESULTS_TABLE\" \"\$TIER2_SECTION\"
  "
}

# The Results table alone, so a match elsewhere in the output cannot pass a test.
results_table() { printf '%s\n' "$output" | sed -n '/^TABLE<<</,/>>>$/p'; }

SWEEP_HIT='{"results":[{"vulns":[{"id":"GHSA-aaaa"}]}]}'

@test "results summary: sweep-only advisory is listed in the table for every gate outcome" {
  local outcome
  for outcome in advisories blocking-age guard; do
    run_sweep_results "$SWEEP_HIT" "$outcome"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"TOTAL=1"* ]] || return 1
    [[ "$(results_table)" == *"| GHSA-aaaa | HIGH | test advisory | OSV (lockfile: \`minimist@"* ]] \
      || { echo "$outcome: $output"; return 1; }
  done
}

@test "results summary: direct and sweep advisories are both listed for every gate outcome" {
  local outcome
  for outcome in advisories blocking-age guard; do
    run_sweep_results "$SWEEP_HIT" "$outcome" $'| GHSA-bbbb | LOW | direct advisory | GHSA |\n'
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"TOTAL=2"* ]] || return 1
    # Whole-line match: the two rows must not run together.
    results_table | grep -qxF '| GHSA-bbbb | LOW | direct advisory | GHSA |' \
      || { echo "$outcome: $output"; return 1; }
    results_table | grep -q '^| GHSA-aaaa | HIGH ' || { echo "$outcome: $output"; return 1; }
  done
}

@test "results summary: an advisory found before the sweep failed is still listed" {
  # GHSA-zzzz has no detail fixture, so the sweep fails after counting GHSA-aaaa.
  run_sweep_results '{"results":[{"vulns":[{"id":"GHSA-aaaa"}]},{"vulns":[{"id":"GHSA-zzzz"}]}]}' \
    scan-error '' "$NPMFX/lock-packages-added.diff"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"TOTAL=1"* ]] || return 1
  [[ "$output" == *"Sweep incomplete"* ]] || return 1
  results_table | grep -q '^| GHSA-aaaa | HIGH ' || { echo "$output"; return 1; }
}

@test "results summary: guard with no package scanned and an image beside it does not deny the image comparison" {
  # Covers an unresolved FROM alone, and an unsupported file (Cargo.lock)
  # beside a successfully compared image: no package was scanned either way.
  IC_GUARD=true IC_SAFETY_ERROR=true run_results_summary true 1 advisory false
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"(not scanned)"* ]] || return 1
  [[ "$output" != *"not applicable"* ]] || return 1
  [[ "$output" == *"FOOTER<<<> No packages could be scanned — see the warning at the top of this comment.>>>"* ]] || return 1
  [[ "$output" != *"No dependencies could be scanned"* ]] || return 1
}

@test "results summary: the old total-failure wording is gone" {
  run grep -c -E 'Dependency extraction failed — manual review required|> Parser could not extract dependencies\. Manual review required' "$WF"
  [ "$output" = "0" ]
}

@test "deps placeholder: TIER1_SCANNED is true with tier-1 packages and false for a tier-2-only sweep" {
  run_deps_placeholder_img "foo 1.0, " "0" "0"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"NPS=false T1=true"* ]] || return 1
  run_deps_placeholder_img "" "3" "0"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"NPS=false T1=false"* ]] || return 1
  run_deps_placeholder_img "" "0" "1"
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"NPS=true T1=false"* ]] || return 1
}

# --- verdict parse / guard status (issue #225) -------------------------------

# guard_verdict_tsv <guard: true|false> — the real script's TSV line, so a
# rewording there cannot silently pass these tests.
guard_verdict_tsv() {
  AUTO_MERGE=true GUARD_TRIGGERED="$1" AGE_ERROR_COUNT=0 AGE_VIOLATION_COUNT=0 \
    SCAN_ERROR_COUNT=0 ADVISORY_COUNT=0 RELEASE_AGE_POLICY=off \
    MINIMUM_RELEASE_AGE_DAYS=7 IMAGE_COUNT=0 bash scripts/safety-verdict.sh
}

# run_verdict_parse <guard> <rc> <tsv> <guard_status_desc>
run_verdict_parse() {
  local block; block=$(extract_named_block "$WF" "verdict parse")
  [ -n "$block" ] || return 1
  VP_G="$1" VP_RC="$2" VP_TSV="$3" VP_GD="$4" run bash -c "
    set -uo pipefail
    GUARD_TRIGGERED=\"\$VP_G\" VERDICT_RC=\"\$VP_RC\" VERDICT_TSV=\"\$VP_TSV\" GUARD_STATUS_DESC=\"\$VP_GD\"
    $block
    printf 'STATE=%s\nSAFETY_ERROR=%s\nAUTO=%s\nDESC<<<%s>>>\n' \"\$GATE_STATE\" \"\$HAS_SAFETY_ERROR\" \"\$AUTO_MERGE_OK\" \"\$STATUS_DESC\"
  "
}

@test "verdict parse: guard status line replaces the verdict's fixed sentence, verdict unchanged" {
  run_verdict_parse true 0 "$(guard_verdict_tsv true)" "Unsupported dependency file: pyproject.toml. Manual review required."
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DESC<<<Unsupported dependency file: pyproject.toml. Manual review required.>>>"* ]] || return 1
  [[ "$output" == *"STATE=error"* ]] || return 1
  [[ "$output" == *"SAFETY_ERROR=true"* ]] || return 1
  [[ "$output" == *"AUTO=false"* ]] || return 1
}

@test "verdict parse: a verdict script failure keeps the Internal text" {
  run_verdict_parse true 2 "" "Unsupported dependency file: pyproject.toml. Manual review required."
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DESC<<<Internal: verdict script rejected inputs — see workflow logs.>>>"* ]] || return 1
  [[ "$output" == *"STATE=error"* ]] || return 1
}

@test "verdict parse: no guard keeps the verdict's text" {
  local tsv; tsv=$(guard_verdict_tsv false)
  run_verdict_parse false 0 "$tsv" ""
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DESC<<<$(printf '%s' "$tsv" | cut -f6)>>>"* ]] || return 1
  [[ "$output" == *"STATE=success"* ]] || return 1
}

@test "verdict parse: guard with no status line falls back to the verdict's sentence" {
  local tsv; tsv=$(guard_verdict_tsv true)
  run_verdict_parse true 0 "$tsv" ""
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"DESC<<<$(printf '%s' "$tsv" | cut -f6)>>>"* ]] || return 1
}

# --- auto-merge (issue #213) -------------------------------------------------

# run_auto_merge <gh_rc> <policy> <image_count> <min_days>
# STATUS_DESC comes from the real verdict script for a clean, auto-merge-eligible
# PR, so a rewording of its "Auto-merge enabled." clause fails these tests.
run_auto_merge() {
  local gh_rc="$1" policy="$2" icount="$3" days="$4"
  local block; block=$(extract_named_block "$WF" "auto-merge")
  local desc
  desc=$(AUTO_MERGE=true GUARD_TRIGGERED=false AGE_ERROR_COUNT=0 \
    AGE_VIOLATION_COUNT=0 SCAN_ERROR_COUNT=0 ADVISORY_COUNT=0 \
    RELEASE_AGE_POLICY="$policy" MINIMUM_RELEASE_AGE_DAYS="$days" \
    IMAGE_COUNT="$icount" bash scripts/safety-verdict.sh | cut -f6)
  [ -n "$desc" ] || return 1
  STATUS_DESC_IN="$desc" run bash -c "
    set -uo pipefail
    gh() { return $gh_rc; }
    AUTO_MERGE_OK=true PR_NUMBER=1 GH_REPO=o/r
    STATUS_DESC=\"\$STATUS_DESC_IN\"
    $block
    printf 'OK=%s\nDESC<<<%s>>>\nNOTE<<<%s>>>\n' \"\$AUTO_MERGE_OK\" \"\$STATUS_DESC\" \"\$AUTO_MERGE_COMMENT_NOTE\"
  "
}

@test "auto-merge: gh rejection downgrades AUTO_MERGE_OK and status for every clean variant" {
  local variant policy icount days desc
  for variant in "off 0 7" "blocking 1 365" "blocking 0 7"; do
    read -r policy icount days <<< "$variant"
    run_auto_merge 1 "$policy" "$icount" "$days" || return 1
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"OK=false"* ]] || return 1
    [[ "$output" != *"Auto-merge enabled"* ]] || return 1
    [[ "$output" == *"Auto-merge could not be enabled; merge manually.>>>"* ]] || return 1
    [[ "$output" != *"NOTE<<<>>>"* ]] || return 1
    desc=$(printf '%s\n' "$output" | sed -n 's/^DESC<<<\(.*\)>>>$/\1/p')
    # GitHub caps status descriptions at 140 characters; bytes >= chars, so a
    # byte count is the stricter, locale-independent bound.
    [ "$(printf '%s' "$desc" | wc -c)" -le 140 ] || return 1
  done
}

@test "auto-merge: gh success leaves AUTO_MERGE_OK and status unchanged" {
  run_auto_merge 0 blocking 0 5 || return 1
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"OK=true"* ]] || return 1
  # Exact literal on purpose: this text is the success-path contract (#213).
  [[ "$output" == *"DESC<<<Clean scan (≥5d, no advisories). Auto-merge enabled.>>>"* ]] || return 1
  [[ "$output" == *"NOTE<<<>>>"* ]] || return 1
}
