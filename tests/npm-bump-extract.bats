bats_require_minimum_version 1.5.0
#!/usr/bin/env bats

# Helper: run the extractor in one mode against a here-string diff.
run_mode() {
  local mode="$1" diff="$2"
  run bash -c "bash scripts/npm-bump-extract.sh --mode=$mode" <<< "$diff"
}

# Helper: run the extractor in one mode against a fixture file.
run_fixture() {
  local mode="$1" fixture="$2"
  run bash scripts/npm-bump-extract.sh "--mode=$mode" < "$fixture"
}

@test "empty input exits 0 with no output in every mode" {
  for mode in deps lockfile-entries cleared-paths; do
    run bash -c "bash scripts/npm-bump-extract.sh --mode=$mode" < /dev/null
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "non-diff input exits 2" {
  run_mode deps "this is not a diff"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a unified diff"* ]]
}

@test "missing --mode exits 2" {
  run bash -c 'bash scripts/npm-bump-extract.sh' < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"--mode="* ]]
}

@test "repeated --mode exits 2" {
  run bash -c 'bash scripts/npm-bump-extract.sh --mode=deps --mode=deps' < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"more than once"* ]]
}

@test "unknown argument exits 2" {
  run bash -c 'bash scripts/npm-bump-extract.sh --mode=deps --bogus' < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument"* ]]
}

@test "unknown mode value exits 2" {
  run bash -c 'bash scripts/npm-bump-extract.sh --mode=nonsense' < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument"* ]]
}

@test "diff with no npm files emits nothing in every mode" {
  for mode in deps lockfile-entries cleared-paths; do
    run_fixture "$mode" tests/fixtures/npm-bump-extract/unrelated-file.diff
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

# Helper: asserts a fixture is fully disqualified. All three modes must emit
# zero rows on STDOUT. Checking only --mode=deps cannot distinguish a
# disqualified file from a clean file with nothing to extract — only
# cleared-paths differs.
#
# `--separate-stderr` is required, not cosmetic. Plain `run` merges stderr into
# $output, and disqualify_lock writes its reason to stderr — so `[ -z "$output" ]`
# under plain `run` can never pass for a fixture that genuinely disqualifies.
# The diagnostic is required behaviour (it is how the workflow explains a red
# gate), so the assertion must scope to stdout rather than the diagnostic being
# suppressed. Verified on bats 1.14.0; --separate-stderr exists since 1.5.0.
assert_disqualified() {
  local fixture="$1"
  for mode in deps lockfile-entries cleared-paths deprecated; do
    run --separate-stderr bash scripts/npm-bump-extract.sh "--mode=$mode" < "$fixture"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "lockfile overrides: change disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-overrides.diff
}

@test "lockfile pnpmfileChecksum change disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-pnpmfile-checksum.diff
}

@test "unrecognized lockfile section disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-unknown-section.diff
}

@test "hunk crossing from catalogs into overrides disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-cross-section.diff
}

@test "integrity change for an unchanged version disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-integrity-only.diff
}

@test "removed metadata under an unchanged key disqualifies after an added key" {
  # The removed engines line belongs to lodash@4.17.21 on the old side, even
  # though it follows the added terser key. Only a removed key may own it.
  assert_disqualified tests/fixtures/npm-bump-extract/lock-old-side-meta-under-added-key.diff
}

@test "settings change disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-settings-change.diff
}

@test "newly created lockfile disqualifies (no section context)" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-new-file.diff
}

@test "unsupported lockfileVersion disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-version-bump.diff
}

@test "multi-document lockfile disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-multidoc.diff
}

@test "importers bump emits one tier-1 row per changed base version" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-simple-bump.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@commitlint/cli\t21.0.2\tnpm\n@commitlint/config-conventional\t21.0.2\tnpm')" ]
}

@test "peer-suffix-only change emits no tier-1 row" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-peer-suffix-only.diff
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "catalogs bump emits a tier-1 row" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-catalog-bump.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@babel/core\t7.29.7\tnpm')" ]
}

@test "specifier-only change emits no row and does not disqualify" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-specifier-only.diff
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run_fixture cleared-paths tests/fixtures/npm-bump-extract/lock-specifier-only.diff
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
}

@test "same package at two versions in two importers yields two rows" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-two-versions.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'lodash\t4.17.21\tnpm\nlodash\t5.0.1\tnpm')" ]
}

@test "tier-2 collects newly added packages entries, skipping snapshots" {
  run_fixture lockfile-entries tests/fixtures/npm-bump-extract/lock-packages-added.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@commitlint/cli\t21.0.2\tnpm\nterser\t5.48.0\tnpm')" ]
}

@test "tier-2 does not leak into tier-1 output" {
  run_fixture deps tests/fixtures/npm-bump-extract/lock-packages-added.diff
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "clean manifest plus lock clears both paths and emits the row" {
  run_fixture deps tests/fixtures/npm-bump-extract/manifest-and-lock-clean.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@commitlint/cli\t21.0.2\tnpm')" ]
  run_fixture cleared-paths tests/fixtures/npm-bump-extract/manifest-and-lock-clean.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'package.json\npnpm-lock.yaml')" ]
}

@test "lifecycle script in manifest disqualifies everything" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-postinstall.diff
}

@test "manifest dep with no matching lock entry disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-uncorroborated.diff
}

@test "manifest without a lockfile disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-without-lock.diff
}

@test "packageManager-only change disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-package-manager.diff
}

@test "dependency added without replacement disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-added-dep.diff
}

@test "dependency removed without replacement disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/manifest-removed-dep.diff
}

@test "wildcard and union ranges are accepted, not rejected" {
  run_fixture cleared-paths tests/fixtures/npm-bump-extract/manifest-exotic-ranges.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'package.json\npnpm-lock.yaml')" ]
}

@test "grouped monorepo: rows from lock, all paths cleared" {
  run_fixture deps tests/fixtures/npm-bump-extract/real-grouped-monorepo.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'lucide-react\t1.28.0\tnpm\nturbo\t2.10.8\tnpm')" ]

  run_fixture cleared-paths tests/fixtures/npm-bump-extract/real-grouped-monorepo.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'apps/desktop/package.json\npackage.json\npnpm-lock.yaml')" ]
}

@test "grouped monorepo: bare-major range does not become a version" {
  # "@vitest/coverage-v8": "^4" is a context line here. This asserts no row
  # ever carries a bare major as its version.
  run_fixture deps tests/fixtures/npm-bump-extract/real-grouped-monorepo.diff
  [ "$status" -eq 0 ]
  ! [[ "$output" =~ $'\t'4$'\t' ]]
}

@test "lockfile-only security update: zero tier-1 rows, tier-2 swept, path cleared" {
  run_fixture deps tests/fixtures/npm-bump-extract/real-lockfile-only.diff
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  run_fixture lockfile-entries tests/fixtures/npm-bump-extract/real-lockfile-only.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'minimist\t1.2.8\tnpm')" ]

  run_fixture cleared-paths tests/fixtures/npm-bump-extract/real-lockfile-only.diff
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
}

@test "version bump that changes peerDependencies: rows extracted, both paths cleared" {
  # From j7an/superpowers-manager#192: git interleaves openai@6.40.0's removed
  # peer lines after the added openai@7.19.0 key, and the new nested
  # peerDependenciesMeta keys must not be read as package keys.
  run_fixture deps tests/fixtures/npm-bump-extract/real-peer-deps-bump.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@earendil-works/pi-coding-agent\t1.1.0\tnpm')" ]

  run_fixture lockfile-entries tests/fixtures/npm-bump-extract/real-peer-deps-bump.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '@earendil-works/pi-coding-agent\t1.1.0\tnpm\nopenai\t7.19.0\tnpm')" ]

  run_fixture cleared-paths tests/fixtures/npm-bump-extract/real-peer-deps-bump.diff
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'tests/container/package.json\ntests/container/pnpm-lock.yaml')" ]
}

# --- deprecated: metadata (issue #205) -------------------------------------

@test "deprecated added: real pi-kit#53 diff clears, scans, and lists the package" {
  local f=tests/fixtures/npm-bump-extract/real-deprecated-added.diff
  run_fixture cleared-paths "$f"
  [ "$output" = "$(printf 'package.json\npnpm-lock.yaml')" ]
  run_fixture deps "$f"
  [ "$output" = "$(printf '@earendil-works/pi-coding-agent\t1.4.0\tnpm\n@earendil-works/pi-tui\t1.4.0\tnpm')" ]
  run_fixture lockfile-entries "$f"
  [ "${#lines[@]}" -eq 8 ]
  run_fixture deprecated "$f"
  [ "$output" = "$(printf '@smithy/core\t3.34.1')" ]
}

@test "deprecated removed: clears and lists nothing" {
  run_fixture cleared-paths tests/fixtures/npm-bump-extract/lock-deprecated-removed.diff
  [ "$output" = "pnpm-lock.yaml" ]
  run_fixture deprecated tests/fixtures/npm-bump-extract/lock-deprecated-removed.diff
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "deprecated reworded: clears and lists the package" {
  run_fixture cleared-paths tests/fixtures/npm-bump-extract/lock-deprecated-reworded.diff
  [ "$output" = "pnpm-lock.yaml" ]
  run_fixture deprecated tests/fixtures/npm-bump-extract/lock-deprecated-reworded.diff
  [ "$output" = "$(printf '@smithy/core\t3.34.1')" ]
}

@test "deprecated under a new key: clears, swept, and listed" {
  local f=tests/fixtures/npm-bump-extract/lock-deprecated-new-key.diff
  run_fixture cleared-paths "$f"
  [ "$output" = "pnpm-lock.yaml" ]
  run_fixture lockfile-entries "$f"
  [ "$output" = "$(printf 'new-pkg\t2.0.0\tnpm')" ]
  run_fixture deprecated "$f"
  [ "$output" = "$(printf 'new-pkg\t2.0.0')" ]
}

@test "deprecated with hidden key: counted, never given the previous hunk's package" {
  # The last key before the second hunk is b-pkg. A stale owner would list it.
  local f=tests/fixtures/npm-bump-extract/lock-deprecated-hidden-key.diff
  run_fixture cleared-paths "$f"
  [ "$output" = "pnpm-lock.yaml" ]
  run_fixture deprecated "$f"
  [ "$output" = "$(printf 'a-pkg\t1.0.0\n\t1')" ]
}

@test "deprecated with hidden key in a second lockfile: owner does not carry across files" {
  run_fixture deprecated tests/fixtures/npm-bump-extract/lock-deprecated-two-files.diff
  [ "$output" = "$(printf 'a-pkg\t1.0.0\n\t1')" ]
}

@test "peer dependency named deprecated at 6 spaces disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-deprecated-peer-name.diff
}

@test "deprecated added alongside a changed resolution disqualifies" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-deprecated-with-resolution.diff
}

@test "multi-line deprecated message fails closed" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-deprecated-multiline.diff
}

@test "deprecated under importers stays disqualified" {
  assert_disqualified tests/fixtures/npm-bump-extract/lock-deprecated-importers.diff
}

@test "embedded carriage return in a changed lockfile line disqualifies" {
  # A lone CR is a YAML line break, so this one diff line would reach pnpm as a
  # second key the parser never examined. Written here rather than as a fixture
  # file so the raw CR cannot be normalized in a checkout.
  printf 'diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml\n--- a/pnpm-lock.yaml\n+++ b/pnpm-lock.yaml\n@@ -100,4 +100,5 @@ packages:\n   a-pkg@1.0.0:\n     resolution: {integrity: sha512-AAAA==}\n+    deprecated: x\r    resolution: {integrity: sha512-EVIL==}\n \n' \
    > "$BATS_TEST_TMPDIR/cr.diff"
  assert_disqualified "$BATS_TEST_TMPDIR/cr.diff"
}

@test "trailing carriage return on a deprecated line still clears" {
  # A CRLF line ending is not an embedded break and must not cause a false red.
  printf 'diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml\n--- a/pnpm-lock.yaml\n+++ b/pnpm-lock.yaml\n@@ -100,4 +100,5 @@ packages:\n   a-pkg@1.0.0:\n     resolution: {integrity: sha512-AAAA==}\n+    deprecated: x\r\n \n' \
    > "$BATS_TEST_TMPDIR/crlf.diff"
  run_fixture cleared-paths "$BATS_TEST_TMPDIR/crlf.diff"
  [ "$output" = "pnpm-lock.yaml" ]
}

# --- --head-dir: entries split across hunks ---------------------------------

NBX=tests/fixtures/npm-bump-extract
SPLIT_REASON="changed metadata for an unchanged package version under packages:"

# run_head <mode> <fixture> <head-dir>
run_head() {
  run bash scripts/npm-bump-extract.sh "--mode=$1" "--head-dir=$3" < "$2"
}

# with_head_blob <diff> <head-file> — print the diff with its index line's
# new-side id replaced by the head file's blob id, as git would have written
# it. For cases that alter a head file and must still pass the identity check.
with_head_blob() {
  local id; id=$(git hash-object --no-filters "$2" | cut -c1-7)
  sed -E "s/^(index [0-9a-f]+\.\.)[0-9a-f]+/\1$id/" "$1"
}

@test "--head-dir: split entry with added lines clears in every lockfile mode" {
  run_head cleared-paths "$NBX/lock-split-added.diff" "$NBX/head/split-added"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
  run_head lockfile-entries "$NBX/lock-split-added.diff" "$NBX/head/split-added"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'openai\t7.59.0\tnpm')" ]
  for mode in deps deprecated; do
    run_head "$mode" "$NBX/lock-split-added.diff" "$NBX/head/split-added"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "split entry without --head-dir is still rejected" {
  run_fixture cleared-paths "$NBX/lock-split-added.diff"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: split entry with removed lines clears" {
  run_head cleared-paths "$NBX/lock-split-removed.diff" "$NBX/head/split-removed"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
}

@test "--head-dir: another package key in the gap is still rejected" {
  run_head cleared-paths "$NBX/lock-split-gap-key.diff" "$NBX/head/split-gap-key"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "a context package key resets both sides after a version bump" {
  local d="$BATS_TEST_TMPDIR" diff invocation
  local args=(--mode=cleared-paths)
  mkdir "$d/base" "$d/head"
  cat > "$d/base/pnpm-lock.yaml" <<'LOCK'
lockfileVersion: '9.0'

packages:

  aaa@1.0.0:
    resolution: {integrity: sha512-AAA}

  bbb@2.0.0:
    resolution: {integrity: sha512-BBB}
LOCK
  sed -e 's/aaa@1\.0\.0:/aaa@1.1.0:/' -e 's/sha512-AAA/sha512-CCC/' \
      -e 's/{integrity: sha512-BBB}/{ integrity: sha512-BBB }/' "$d/base/pnpm-lock.yaml" > "$d/head/pnpm-lock.yaml"
  run git -C "$d" diff --no-index --no-color -U3 -- base/pnpm-lock.yaml head/pnpm-lock.yaml
  [ "$status" -eq 1 ] || return 1
  diff="$output"
  for invocation in default with-head; do
    if [ "$invocation" = with-head ]; then args+=("--head-dir=$d"); fi
    run --separate-stderr bash scripts/npm-bump-extract.sh "${args[@]}" <<< "$diff"
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
    [ "${#stderr_lines[@]}" -eq 2 ] || return 1
    [[ "${stderr_lines[0]}" == *"$SPLIT_REASON: -    resolution: {integrity: sha512-BBB}" ]] || return 1
    [[ "${stderr_lines[1]}" == *"$SPLIT_REASON: +    resolution: { integrity: sha512-BBB }" ]] || return 1
  done
}

@test "--head-dir: a commented package key in context ends proof on both sides" {
  local d="$BATS_TEST_TMPDIR" change
  for change in added removed; do
    # The next package starts in the first hunk, before the unchanged gap.
    sed 's/^    engines: .*/  example@1.0.0: # compatibility note/' \
      "$NBX/head/split-$change/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
    sed 's/^     engines: .*/   example@1.0.0: # compatibility note/' \
      "$NBX/lock-split-$change.diff" > "$d/body.diff"
    with_head_blob "$d/body.diff" "$d/pnpm-lock.yaml" > "$d/commented.diff"
    run_head cleared-paths "$d/commented.diff" "$d"
    [ "$status" -eq 0 ] || return 1
    [[ "$output" == *"$SPLIT_REASON"*"google-auth-library:"* ]] || return 1
    ! grep -qx 'pnpm-lock.yaml' <<< "$output" || return 1
  done
}

@test "--head-dir: an edited annotated package key ends proof only on its side" {
  local d="$BATS_TEST_TMPDIR" key='  example@1.0.0: # compatibility note'
  local side marker value
  mkdir "$d/base" "$d/head"
  sed '/^snapshots:/,$d' "$NBX/head/split-added/pnpm-lock.yaml" > "$d/packages"
  for side in base head; do
    sed 's/openai@7\.59\.0:/openai@7.19.0:/' "$d/packages" > "$d/base/pnpm-lock.yaml"
    cp "$d/packages" "$d/head/pnpm-lock.yaml"
    # Only one side starts a new package. On the other, dev belongs to openai.
    printf '%s\n' "$key" >> "$d/$side/pnpm-lock.yaml"
    printf '\n    dev: true\n' >> "$d/base/pnpm-lock.yaml"
    printf '\n    dev: false\n' >> "$d/head/pnpm-lock.yaml"
    run git -C "$d" diff --no-index --no-color -U3 -- base/pnpm-lock.yaml head/pnpm-lock.yaml
    [ "$status" -eq 1 ] || return 1
    run --separate-stderr bash scripts/npm-bump-extract.sh --mode=cleared-paths "--head-dir=$d" <<< "$output"
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
    case "$side" in
      base) marker=-; value=true ;;
      head) marker=+; value=false ;;
    esac
    [ "${#stderr_lines[@]}" -eq 2 ] || return 1
    [[ "${stderr_lines[0]}" == *"$SPLIT_REASON: $marker$key" ]] || return 1
    [[ "${stderr_lines[1]}" == *"$SPLIT_REASON: ${marker}    dev: $value" ]] || return 1
  done
}

@test "--head-dir: a diff anchor that does not match the head file is still rejected" {
  # Head file and index id stay fixed, so the identity check passes; only the
  # anchor comparison can reject. Each anchor is varied on its own.
  local d="$BATS_TEST_TMPDIR/anchor"
  mkdir -p "$d"
  # First body line of the second hunk.
  awk '/^@@/{n++; print; next} n==2 && !done {print " # not the head line"; done=1; next} {print}' \
    "$NBX/lock-split-added.diff" > "$d/first.diff"
  # Last body line of the first hunk.
  awk '{l[NR]=$0} /^@@/{h[++n]=NR} END{for(i=1;i<=NR;i++) print (i==h[2]-1 ? " # not the head line" : l[i])}' \
    "$NBX/lock-split-added.diff" > "$d/last.diff"
  for variant in first last; do
    ! cmp -s "$d/$variant.diff" "$NBX/lock-split-added.diff"
    run_head cleared-paths "$d/$variant.diff" "$NBX/head/split-added"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$SPLIT_REASON"* ]]
    ! grep -qx 'pnpm-lock.yaml' <<< "$output"
  done
}

@test "--head-dir: first hunk of a file under a hidden unchanged key is still rejected" {
  run_head cleared-paths "$NBX/lock-first-hunk-meta.diff" "$NBX/head/first-hunk-meta"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir specified twice exits 2" {
  run bash -c 'printf "" | bash scripts/npm-bump-extract.sh --mode=deps --head-dir=a --head-dir=b'
  [ "$status" -eq 2 ]
  [[ "$output" == *"npm-bump-extract.sh: --head-dir specified more than once"* ]]
}

@test "--head-dir: directory without the lockfile leaves the split rejected" {
  run_head cleared-paths "$NBX/lock-split-added.diff" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: CRLF head lockfile still clears the split entry" {
  # A CRLF lockfile's diff carries the CRs too and names the CRLF blob.
  local d="$BATS_TEST_TMPDIR/crlf"
  mkdir -p "$d"
  sed $'s/$/\r/' "$NBX/head/split-added/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
  sed $'s/$/\r/' "$NBX/lock-split-added.diff" > "$d/body.diff"
  with_head_blob "$d/body.diff" "$d/pnpm-lock.yaml" > "$d/crlf.diff"
  run_head cleared-paths "$d/crlf.diff" "$d"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
}

@test "--head-dir: stale head whose anchors match but whose gap hides a package key is still rejected" {
  # The true head has bbb's key in the gap. This stale copy swaps that key for
  # an indented line, so both anchors match and its gap looks clean; only the
  # blob identity shows it is not the diff's new side.
  local d="$BATS_TEST_TMPDIR/stale"
  mkdir -p "$d"
  sed 's/^  bbb@2\.0\.0:$/    hasBin: true/' "$NBX/head/split-gap-key/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
  ! cmp -s "$d/pnpm-lock.yaml" "$NBX/head/split-gap-key/pnpm-lock.yaml"
  run_head cleared-paths "$NBX/lock-split-gap-key.diff" "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: gap line with an embedded carriage return is still rejected" {
  # First hidden line after the first hunk: new-side start + count.
  local d="$BATS_TEST_TMPDIR/crgap" gap
  mkdir -p "$d"
  gap=$(awk '/^@@/{split($3,a,/[+,]/); print a[2]+a[3]; exit}' "$NBX/lock-split-added.diff")
  awk -v n="$gap" 'NR==n{printf "%s\r  evil@1.0.0:\n", $0; next} {print}' \
    "$NBX/head/split-added/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
  with_head_blob "$NBX/lock-split-added.diff" "$d/pnpm-lock.yaml" > "$d/cr.diff"
  run_head cleared-paths "$d/cr.diff" "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: context line with an embedded carriage return is still rejected" {
  # The engines line is context in the first hunk and is not an anchor. The CR
  # goes into both the head file and the diff, so identity and anchors hold.
  local d="$BATS_TEST_TMPDIR/crctx"
  mkdir -p "$d"
  awk '/^    engines: \{node: .>=22/{printf "%s\r  evil@1.0.0:\n", $0; next} {print}' \
    "$NBX/head/split-added/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
  awk '/^     engines: \{node: .>=22/{printf "%s\r  evil@1.0.0:\n", $0; next} {print}' \
    "$NBX/lock-split-added.diff" > "$d/body.diff"
  [ "$(grep -c $'\r' "$d/pnpm-lock.yaml")" -eq 1 ]
  [ "$(grep -c $'\r' "$d/body.diff")" -eq 1 ]
  with_head_blob "$d/body.diff" "$d/pnpm-lock.yaml" > "$d/cr.diff"
  run_head cleared-paths "$d/cr.diff" "$d"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: a context CR in the second hunk clears restored proof" {
  local d="$BATS_TEST_TMPDIR" change marker
  # gamma is inside hunk 2, after its first anchor and before the changed lines.
  for change in added removed; do
    sed $'s/ gamma:$/ gamma:\r      # note/' "$NBX/head/split-$change/pnpm-lock.yaml" > "$d/pnpm-lock.yaml"
    sed $'s/ gamma:$/ gamma:\r      # note/' "$NBX/lock-split-$change.diff" > "$d/body.diff"
    with_head_blob "$d/body.diff" "$d/pnpm-lock.yaml" > "$d/cr.diff"
    run --separate-stderr bash scripts/npm-bump-extract.sh --mode=cleared-paths "--head-dir=$d" < "$d/cr.diff"
    [ "$status" -eq 0 ] || return 1
    [ -z "$output" ] || return 1
    case "$change" in
      added) marker=+ ;;
      removed) marker=- ;;
    esac
    [ "${#stderr_lines[@]}" -eq 2 ] || return 1
    [[ "${stderr_lines[0]}" == *"$SPLIT_REASON: ${marker}      google-auth-library:" ]] || return 1
    [[ "${stderr_lines[1]}" == *"$SPLIT_REASON: ${marker}        optional: true" ]] || return 1
  done
}

@test "--head-dir: a restored flag does not survive a later sectionless header" {
  # Hunk 2 is a proven carry-over. Hunk 3's header names no section and its
  # gap hides bbb's key: the flag restored for hunk 2 must not reach hunk 3.
  awk '/^@@/{n++; if (n==3) sub(/ packages:$/, "")} {print}' \
    "$NBX/lock-split-three.diff" > "$BATS_TEST_TMPDIR/three.diff"
  ! cmp -s "$BATS_TEST_TMPDIR/three.diff" "$NBX/lock-split-three.diff"
  run_head cleared-paths "$BATS_TEST_TMPDIR/three.diff" "$NBX/head/split-three"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$SPLIT_REASON"*"some-peer:"* ]]
  [[ "$output" != *"google-auth-library"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "--head-dir: a flag inherited through a sectionless header is not restored later" {
  # Hunk 1 changes aaa's key. Hunk 2's header names no section and its gap
  # hides bbb's key, so today's parser carries aaa's flag into bbb's entry.
  # Hunk 3 is named and its gap passes every check, but the flag it would
  # restore was never proven for bbb. The result must equal today's.
  awk '/^@@/{n++; if (n==2) sub(/ packages:$/, "")} {print}' \
    "$NBX/lock-split-inherited.diff" > "$BATS_TEST_TMPDIR/inherited.diff"
  ! cmp -s "$BATS_TEST_TMPDIR/inherited.diff" "$NBX/lock-split-inherited.diff"
  run_fixture cleared-paths "$BATS_TEST_TMPDIR/inherited.diff"
  local today="$output"
  run_head cleared-paths "$BATS_TEST_TMPDIR/inherited.diff" "$NBX/head/split-inherited"
  [ "$status" -eq 0 ]
  [ "$output" = "$today" ]
  [[ "$output" == *"$SPLIT_REASON"*"peer-two:"* ]]
  [[ "$output" != *"peer-one:"* ]]
  ! grep -qx 'pnpm-lock.yaml' <<< "$output"
}

@test "sectionless hunk header keeps its existing result without --head-dir" {
  # Today a header that names no section leaves the flags as they were, so
  # this diff is cleared. The carry-over must not change that branch.
  awk '/^@@/{n++; if (n==2) sub(/ packages:$/, "")} {print}' \
    "$NBX/lock-split-added.diff" > "$BATS_TEST_TMPDIR/sectionless.diff"
  run_fixture cleared-paths "$BATS_TEST_TMPDIR/sectionless.diff"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
}

@test "--head-dir: newly cleared split reports a hidden-owner deprecated line as unnamed" {
  run_head cleared-paths "$NBX/lock-split-deprecated.diff" "$NBX/head/split-deprecated"
  [ "$status" -eq 0 ]
  [ "$output" = "pnpm-lock.yaml" ]
  run_head deprecated "$NBX/lock-split-deprecated.diff" "$NBX/head/split-deprecated"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '\t1')" ]
}

@test "--head-dir: each lockfile verifies its own head before carrying proof" {
  local d="$BATS_TEST_TMPDIR"
  mkdir -p "$d/head/sub"
  cp "$NBX/head/split-added/pnpm-lock.yaml" "$d/head/pnpm-lock.yaml"
  cp "$NBX/head/split-removed/pnpm-lock.yaml" "$d/head/sub/pnpm-lock.yaml"
  cp "$NBX/lock-split-added.diff" "$d/two.diff"
  sed 's|/pnpm-lock.yaml|/sub/pnpm-lock.yaml|g' "$NBX/lock-split-removed.diff" >> "$d/two.diff"

  # Both files have two hunks and distinct expected blobs. The root file
  # populates the hash cache before the parser reaches the nested file.
  run --separate-stderr bash scripts/npm-bump-extract.sh --mode=cleared-paths "--head-dir=$d/head" < "$d/two.diff"
  [ "$status" -eq 0 ] || return 1
  [ -z "$stderr" ] || return 1
  grep -Fxq 'sub/pnpm-lock.yaml' <<< "$output" || return 1

  # Only the nested file's identity changes. Its anchors and gap still match.
  printf '\n# stale copy\n' >> "$d/head/sub/pnpm-lock.yaml"
  run --separate-stderr bash scripts/npm-bump-extract.sh --mode=cleared-paths "--head-dir=$d/head" < "$d/two.diff"
  [ "$status" -eq 0 ] || return 1
  [ -z "$output" ] || return 1
  [[ "$stderr" == *"sub/pnpm-lock.yaml: $SPLIT_REASON"* ]] || return 1
}
