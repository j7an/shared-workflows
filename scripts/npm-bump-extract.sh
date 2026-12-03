#!/usr/bin/env bash
# npm-bump-extract.sh — diff-aware extractor for package.json + pnpm-lock.yaml.
#
# Owns all npm-ecosystem diff semantics for the dependency-safety workflow.
# Emits tier-1 declared dependency rows (mode=deps), tier-2 newly introduced
# lockfile versions (mode=lockfile-entries), the paths it proved parseable
# (mode=cleared-paths), or packages gaining a deprecated: line
# (mode=deprecated). Files with any unrecognized changed line are
# disqualified and left unsupported so the fail-loud guard fires.
#
# Input:  unified diff on stdin
# Flag:   --mode=deps | --mode=lockfile-entries | --mode=cleared-paths | --mode=deprecated (exactly one)
#         --head-dir=DIR (optional; DIR/<path> is the PR-head lockfile)
# Output (deps):             TSV <name>\t<version>\tnpm, sorted by name, deduped
# Output (lockfile-entries): TSV <name>\t<version>\tnpm, sorted by name, deduped
# Output (cleared-paths):    newline-delimited paths, sorted, deduped
# Output (deprecated):       TSV <name>\t<version>, sorted, deduped, then one final
#                            \t<count> line when any added deprecated: line had no
#                            package key in the diff. The empty first field cannot
#                            be forged: split_package_key rejects an empty name.
# Exit:   0 on success (possibly zero rows)
#         2 on malformed input, missing --mode, repeated flag, unknown argument
#
# Bash 3.2 compatible: no `declare -A`, no `mapfile`/`readarray`. Dedup uses a
# newline-delimited string sentinel, matching scripts/extract-deps.sh.
#
# See docs/superpowers/specs/2026-08-04-npm-pnpm-dependency-safety-design.md.

set -euo pipefail

# Maximum tier-2 entries per PR. Exceeding it disqualifies the lockfile rather
# than truncating the sweep — a truncated scan reported as complete is the one
# outcome this helper must never produce. 1000 is ~4x the largest observed real
# Dependabot pnpm PR (253 entries).
TIER2_MAX_ENTRIES=1000

# Lockfile format versions this parser understands. The parser keys on the
# declared format version and on structure, never on which pnpm produced the
# file — a future divergence must be a clean red gate, not a silent
# correctness bug.
SUPPORTED_LOCKFILE_VERSIONS=$'\n9.0\n'

MODE=""
HEAD_DIR=""
head_dir_seen=0
for arg in "$@"; do
  case "$arg" in
    --mode=deps|--mode=lockfile-entries|--mode=cleared-paths|--mode=deprecated)
      if [ -n "$MODE" ]; then
        echo "npm-bump-extract.sh: --mode specified more than once" >&2
        exit 2
      fi
      MODE="${arg#--mode=}"
      ;;
    --head-dir=*)
      if [ "$head_dir_seen" -eq 1 ]; then
        echo "npm-bump-extract.sh: --head-dir specified more than once" >&2
        exit 2
      fi
      head_dir_seen=1
      HEAD_DIR="${arg#--head-dir=}"
      ;;
    *)
      echo "npm-bump-extract.sh: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

if [ -z "$MODE" ]; then
  echo "npm-bump-extract.sh: --mode=deps, --mode=lockfile-entries, --mode=cleared-paths, or --mode=deprecated required" >&2
  exit 2
fi

input=$(cat)

# Empty input → exit 0 with no output (matches extract-deps.sh).
if [ -z "$input" ]; then
  exit 0
fi

# Malformed input detection: here-string (not pipeline) to avoid SIGPIPE under
# pipefail on large valid diffs (issue #50 pattern).
if ! grep -qE '^(\+\+\+|---|@@|diff --git)' <<< "$input"; then
  echo "npm-bump-extract.sh: input is not a unified diff" >&2
  exit 2
fi

# --- Path classification ---
# Only these two filenames are in scope. package-lock.json and yarn.lock are
# deliberately NOT handled here; they stay unsupported and fail closed.
classify_path() {
  local path="$1" base="${path##*/}"
  case "$base" in
    pnpm-lock.yaml) printf 'lock' ;;
    package.json)   printf 'manifest' ;;
    *)              printf '' ;;
  esac
}

# --- Globals ---
lock_path=""
lock_verdict="absent"          # absent | clean | disqualified
manifest_paths=$'\n'           # newline-delimited, leading+trailing newline
tier1_rows=()
tier2_rows=()
corroborate=$'\n'              # "\n<name>\n" for names whose lock entry changed
seen_tier1=$'\n'
seen_tier2=$'\n'
deprecated_rows=()
seen_deprecated=$'\n'
deprecated_unnamed=0

# disqualify_lock <reason> — mark the lockfile unusable and explain why.
disqualify_lock() {
  lock_verdict="disqualified"
  echo "npm-bump-extract.sh: ${lock_path:-pnpm-lock.yaml}: $1" >&2
}

# Disposition of each pnpm-lock.yaml top-level section (spec §6.1).
# The complete column-0 key set was taken from a real pnpm 12.0.0-beta.4
# lockfile. Anything absent from this list disqualifies, so a
# dependency-bearing section added by a future pnpm release produces a red
# gate rather than a silent gap in the completeness claim.
section_disposition() {
  case "$1" in
    importers:|catalogs:)                     printf 'tier1' ;;
    packages:)                                printf 'tier2' ;;
    snapshots:)                               printf 'inert' ;;
    lockfileVersion:)                         printf 'version' ;;
    settings:)                                printf 'disqualify' ;;
    overrides:|patchedDependencies:)          printf 'disqualify' ;;
    pnpmfileChecksum:)                        printf 'disqualify' ;;
    packageExtensionsChecksum:)               printf 'disqualify' ;;
    *)                                        printf 'unknown' ;;
  esac
}

# set_section <section-with-colon> — apply a section and its disposition.
# A disqualifying section only trips the verdict when a line under it actually
# changed; merely passing through it in context is harmless.
set_section() {
  current_section="$1"
  current_disposition=$(section_disposition "$1")
  seen_column0=1
  reset_tier2_changes
}

reset_tier2_changes() {
  tier2_old_changed=0; tier2_new_changed=0
  old_proven=0; new_proven=0
}

# base_version <version-string> — strip pnpm's peer-dependency suffix.
# "21.0.2(@types/node@22.19.9)" → "21.0.2"
base_version() {
  printf '%s' "${1%%(*}"
}

# note_corroborated <name> — record that this dependency's lock entry changed.
note_corroborated() {
  case "$corroborate" in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  corroborate="${corroborate}${1}"$'\n'
}

# emit_tier1 <name> <version>
# Dedup key is name@version, NOT name. A pnpm workspace can resolve the same
# package at different versions in different importers; keying on name alone
# drops one of them and produces a scanned-claim over an unscanned version.
emit_tier1() {
  local key="$1@$2"
  case "$seen_tier1" in
    *$'\n'"$key"$'\n'*) return 0 ;;
  esac
  seen_tier1="${seen_tier1}${key}"$'\n'
  tier1_rows+=("$1"$'\t'"$2"$'\t'"npm")
}

# flush_entry — called at each entry/section/file boundary. Emits a tier-1 row
# when the base version changed, and records corroboration when either the
# specifier or the base version changed.
flush_entry() {
  local name="$1" minus="$2" plus="$3" spec="$4"
  [ -z "$name" ] && return 0
  local mb pb
  mb=$(base_version "$minus")
  pb=$(base_version "$plus")
  if [ -n "$plus" ] && [ "$mb" != "$pb" ]; then
    emit_tier1 "$name" "$pb"
    note_corroborated "$name"
  elif [ "$spec" -eq 1 ]; then
    note_corroborated "$name"
  fi
}

# emit_tier2 <name> <version>
# Keyed on name@version for the same reason as emit_tier1 (§6.4).
emit_tier2() {
  local key="$1@$2"
  case "$seen_tier2" in
    *$'\n'"$key"$'\n'*) return 0 ;;
  esac
  seen_tier2="${seen_tier2}${key}"$'\n'
  tier2_rows+=("$1"$'\t'"$2"$'\t'"npm")
}

# note_deprecated <'name\tversion' or empty> — record an added deprecated: line.
# An empty owner means the package key is outside the diff's context lines.
note_deprecated() {
  if [ -z "$1" ]; then
    deprecated_unnamed=$((deprecated_unnamed + 1))
    return 0
  fi
  case "$seen_deprecated" in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  seen_deprecated="${seen_deprecated}${1}"$'\n'
  deprecated_rows+=("$1")
}

# split_package_key <'name@version'> — sets _pkg_name and _pkg_version.
# Scoped names start with '@', so the split is on the LAST '@'.
split_package_key() {
  local key="$1"
  _pkg_name="${key%@*}"
  _pkg_version="${key##*@}"
  [ -n "$_pkg_name" ] && [ -n "$_pkg_version" ]
}

# Lifecycle-script keys. Corroboration already excludes these structurally —
# a lifecycle key can never appear in an importers-derived dependency set —
# but the denylist makes the security property visible in the code rather
# than implied.
#
# Lifecycle script names ONLY. `version` and `dependencies` were removed: there
# is a real npm package named `version`, and denylisting it would reject a
# legitimate bump. A denylist must not overlap the namespace it sits beside.
LIFECYCLE_KEYS=$'\npreinstall\ninstall\npostinstall\npreprepare\nprepare\npostprepare\nprepublish\nprepublishOnly\npublish\npostpublish\nprepack\npostpack\npreuninstall\nuninstall\npostuninstall\npreversion\npostversion\n'

# is_valid_range <specifier> — npm version-range grammar. A shell command is
# not a range, which is what keeps `"postinstall": "curl … | sh"` out.
#
# The grammar must accept everything npm permits, or it becomes a
# false-positive generator that red-gates real manifests on unrelated bumps.
# Verified against live registry data: eslint declares `"jiti": "*"`, and vite
# declares `"esbuild": "^0.27.0 || ^0.28.0"` and
# `"@types/node": "^20.19.0 || >=22.12.0"`.
is_valid_range() {
  local spec="$1" part rest
  # Protocol forms are whole-string.
  case "$spec" in
    workspace:*|catalog:*|npm:*) return 0 ;;
  esac
  # `||` unions: every alternative must itself be a valid range.
  case "$spec" in
    *\|\|*)
      rest="$spec"
      while [ -n "$rest" ]; do
        part="${rest%%\|\|*}"
        is_valid_simple_range "$part" || return 1
        [ "$part" = "$rest" ] && break
        rest="${rest#*\|\|}"
      done
      return 0
      ;;
  esac
  is_valid_simple_range "$spec"
}

# is_valid_simple_range <specifier> — one alternative of a range union.
# Accepts space-joined intersections (">=1.0.0 <2.0.0") and hyphen ranges
# ("1.2.3 - 2.3.4") by validating each whitespace-separated token.
#
# GLOBBING MUST BE OFF around the word-split loop. With globbing on, an
# unquoted `$spec` of `*` is expanded against the working directory, so the
# bare `*` range (eslint declares `"jiti": "*"`) is accepted or rejected
# depending on whether the cwd happens to contain files. That makes the
# result environment-dependent — the test suite would pass locally and fail
# in CI, or vice versa. Verified: without `set -f`, `*` is rejected from a
# populated directory and accepted from an empty one.
is_valid_simple_range() {
  local spec="$1" tok rc=0 restore_glob=0
  # Trim.
  spec="${spec#"${spec%%[![:space:]]*}"}"
  spec="${spec%"${spec##*[![:space:]]}"}"
  [ -z "$spec" ] && return 1
  case "$-" in *f*) ;; *) restore_glob=1; set -f ;; esac
  for tok in $spec; do
    case "$tok" in
      -) continue ;;                 # hyphen-range separator
      \*|x|X) continue ;;            # bare wildcard
    esac
    # Comparator/caret/tilde prefix, then a (possibly partial, possibly
    # wildcarded) version with optional prerelease/build metadata.
    if ! [[ "$tok" =~ ^(\^|~\>?|\>=|\<=|\>|\<|=|v)?[0-9]+(\.([0-9]+|[xX\*]))*([-+][0-9A-Za-z.-]+)?$ ]]; then
      rc=1
      break
    fi
  done
  # Restore on every exit path — a bare `return 1` inside the loop would leave
  # globbing disabled for the rest of the script.
  [ "$restore_glob" -eq 1 ] && set +f
  return "$rc"
}

manifest_verdict="clean"
minus_names=$'\n'
plus_names=$'\n'

disqualify_manifest() {
  manifest_verdict="disqualified"
  echo "npm-bump-extract.sh: $1" >&2
}

# --- Pass 2: manifests ---
pass2_manifests() {
  local line path kind name spec prefix
  local in_manifest=0 current=""
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^diff[[:space:]]--git[[:space:]]a/([^[:space:]]+)[[:space:]]b/([^[:space:]]+) ]]; then
      path="${BASH_REMATCH[2]}"
      kind=$(classify_path "$path")
      if [ "$kind" = "manifest" ]; then
        in_manifest=1
        current="$path"
      else
        in_manifest=0
      fi
      continue
    fi
    [ "$in_manifest" -eq 1 ] || continue
    [[ "$line" == +++* ]] && continue
    [[ "$line" == ---[[:space:]]* ]] && continue
    [[ "$line" =~ ^@@ ]] && continue
    # Only changed lines are judged; context lines are inert.
    [[ "$line" =~ ^[+-] ]] || continue

    if ! [[ "$line" =~ ^([+-])[[:space:]]*\"([^\"]+)\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"[[:space:]]*,?[[:space:]]*$ ]]; then
      disqualify_manifest "$current: unrecognized changed line: ${line}"
      continue
    fi
    prefix="${BASH_REMATCH[1]}"
    name="${BASH_REMATCH[2]}"
    spec="${BASH_REMATCH[3]}"

    case "$LIFECYCLE_KEYS" in
      *$'\n'"$name"$'\n'*)
        disqualify_manifest "$current: lifecycle key changed: $name"
        continue
        ;;
    esac

    if ! is_valid_range "$spec"; then
      disqualify_manifest "$current: value is not a valid npm range: \"$name\": \"$spec\""
      continue
    fi

    case "$corroborate" in
      *$'\n'"$name"$'\n'*) ;;
      *)
        disqualify_manifest "$current: \"$name\" changed with no matching lockfile entry"
        continue
        ;;
    esac

    # Record the side this name appeared on, scoped to the file. Duplicates on
    # the same side mean the same key changed twice, which is malformed.
    if [ "$prefix" = "-" ]; then
      case "$minus_names" in
        *$'\n'"$current|$name"$'\n'*)
          disqualify_manifest "$current: duplicate removed key: $name"
          continue
          ;;
      esac
      minus_names="${minus_names}${current}|${name}"$'\n'
    else
      case "$plus_names" in
        *$'\n'"$current|$name"$'\n'*)
          disqualify_manifest "$current: duplicate added key: $name"
          continue
          ;;
      esac
      plus_names="${plus_names}${current}|${name}"$'\n'
    fi
  done <<< "$input"

  # Pairing check (spec §6.2). Every changed dependency must appear on BOTH
  # sides — a replacement. An unmatched `+` is a dependency ADDED and an
  # unmatched `-` is one REMOVED; both are unusual shapes for a Dependabot
  # version-update PR and get human review. A new package entering the tree
  # through a dependency-safety PR is the typosquat vector, and a freshly
  # published malicious package has no advisories yet, so it scans clean.
  local entry
  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    case "$plus_names" in
      *$'\n'"$entry"$'\n'*) ;;
      *) disqualify_manifest "${entry%%|*}: dependency removed without replacement: ${entry##*|}" ;;
    esac
  done <<< "$(printf '%s' "$minus_names")"

  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    case "$minus_names" in
      *$'\n'"$entry"$'\n'*) ;;
      *) disqualify_manifest "${entry%%|*}: dependency added without replacement: ${entry##*|}" ;;
    esac
  done <<< "$(printf '%s' "$plus_names")"
}

# --- Pass 1: lockfile ---

# Check both context anchors and the unchanged lines strictly between them.
# Pass anchor text via the environment so awk compares literal backslashes.
head_has_hunk_boundary() {
  local head_file="$1" previous_start="$2" previous_count="$3" next_start="$4"
  LC_ALL=C PREVIOUS_ANCHOR="$5" NEXT_ANCHOR="$6" awk \
    -v start="$previous_start" -v count="$previous_count" -v next_start="$next_start" '
    BEGIN {
      previous_end = start + count - 1
      if (start < 1 || count < 1 || next_start <= previous_end) exit
    }
    NR >= previous_end {
      sub(/\r$/, "")
      if (index($0, "\r")) exit
      if (NR == previous_end) {
        if ("_" $0 != "_" ENVIRON["PREVIOUS_ANCHOR"]) exit
      } else if (NR == next_start) {
        matched = ("_" $0 == "_" ENVIRON["NEXT_ANCHOR"])
        exit
      } else if ($0 != "" && $0 !~ /^    /) {
        exit
      }
    }
    END { exit !matched }
  ' 2>/dev/null < "$head_file"
}

pass1_lock() {
  local line kind path
  local in_lock=0
  local current_section=""
  local current_disposition=""
  local seen_column0=0
  local section=""
  local declared=""
  local entry_name="" minus_ver="" plus_ver="" spec_changed=0
  local tier2_old_changed=0 tier2_new_changed=0
  # Changed-key flags keep legacy parser behavior. Proven flags can extend
  # that evidence across a verified boundary and are cleared independently.
  local old_proven=0 new_proven=0
  local tier2_new_owner=""
  local shallow_line_re='^([ +-]) {0,3}[^ #]'
  local hunk_range_re='^@@ -[0-9]+(,[0-9]+)? \+([0-9]+)(,([0-9]+))? @@($|[[:space:]])'
  local head_index="" head_blob="" head_file
  local seen_hunk=0 hunk_start="" hunk_count="" last_body_line="" hunk_has_cr=0
  local previous_start previous_count previous_last
  local carry_old=0 carry_new=0
  while IFS= read -r line; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^diff[[:space:]]--git[[:space:]] ]]; then
      head_index=""; head_blob=""
      seen_hunk=0; hunk_start=""; hunk_count=""; last_body_line=""; hunk_has_cr=0
      carry_old=0; carry_new=0
      old_proven=0; new_proven=0
    fi
    if [[ "$line" =~ ^diff[[:space:]]--git[[:space:]]a/([^[:space:]]+)[[:space:]]b/([^[:space:]]+) ]]; then
      path="${BASH_REMATCH[2]}"
      kind=$(classify_path "$path")
      if [ "$kind" = "lock" ]; then
        in_lock=1
        lock_path="$path"
        [ "$lock_verdict" = "absent" ] && lock_verdict="clean"
      else
        in_lock=0
        if [ "$kind" = "manifest" ]; then
          case "$manifest_paths" in
            *$'\n'"$path"$'\n'*) ;;
            *) manifest_paths="${manifest_paths}${path}"$'\n' ;;
          esac
        fi
      fi
      continue
    fi
    [ "$in_lock" -eq 1 ] || continue
    # Hunk header seeds the section. git's function-context heuristic reports
    # the nearest column-0 line, which for pnpm-lock.yaml is a section name.
    # Verified across 1004 hunk headers in three real Dependabot PRs.
    if [[ "$line" =~ ^@@ ]]; then
      # Reset here rather than in set_section: a hunk header can carry no
      # section text, and a stale owner would name the wrong package.
      tier2_new_owner=""
      # Take the section from the text AFTER the closing "@@" only.
      # `${line##*@@ }` is WRONG here: on a whole-file-add header
      # `@@ -0,0 +1,8 @@` the closing "@@" has no trailing space, so the glob
      # matches the LEADING "@@ " instead and yields "-0,0" — a non-empty
      # string that satisfies `[ -n "$section" ]` and silently skips the
      # no-section-context disqualification below. A brand-new lockfile would
      # then be reported as parseable and cleared. Verified on bash 3.2.57.
      # `[^@]*` is safe because a hunk range contains only digits, commas,
      # spaces and +/-, so it cannot swallow an "@" in a section name
      # (e.g. `@@ -1,2 +1,2 @@ lodash@4.17.21:` still yields the full key).
      section=""
      if [[ "$line" =~ ^@@[^@]*@@[[:space:]]*(.*)$ ]]; then
        section="${BASH_REMATCH[1]}"
        section="${section%%[[:space:]]*}"
      fi
      carry_old=0; carry_new=0
      if [ -n "$HEAD_DIR" ]; then
        seen_hunk=1
        previous_start="$hunk_start"; previous_count="$hunk_count"; previous_last="$last_body_line"
        hunk_start=""; hunk_count=""
        if [[ "$line" =~ $hunk_range_re ]]; then
          hunk_start="${BASH_REMATCH[2]}"
          hunk_count="${BASH_REMATCH[4]:-1}"
        fi
        # The next line must supply the second anchor before either flag is restored.
        if [ -n "$head_index" ] && [ -n "$previous_start" ] && [ -n "$hunk_start" ] \
           && [[ "$hunk_count" == *[1-9]* && "$previous_last" == ' '* ]] \
           && [ -n "$section" ] && [ "$section" = "$current_section" ] && [ "$hunk_has_cr" -eq 0 ]; then
          carry_old="$old_proven"; carry_new="$new_proven"
        fi
        last_body_line=""; hunk_has_cr=0
      fi
      if [ -n "$section" ]; then
        set_section "$section"
      elif [ "$seen_column0" -eq 0 ]; then
        # No trailing context and no column-0 key seen yet: this is a newly
        # created lockfile arriving as one @@ -0,0 +1,N @@ hunk. Nothing
        # anchors the section state, so nothing can be proven.
        disqualify_lock "hunk header carries no section context"
      fi
      old_proven=0; new_proven=0
      continue
    fi

    if [ -n "$HEAD_DIR" ]; then
      if [ "$seen_hunk" -eq 0 ] && [[ "$line" =~ ^index[[:space:]][0-9a-f]+\.\.([0-9a-f]{7,})([[:space:]]|$) ]]; then
        head_index="${BASH_REMATCH[1]}"
      fi
      if [ "$carry_old" -eq 1 ] || [ "$carry_new" -eq 1 ]; then
        head_file="$HEAD_DIR/$lock_path"
        # Hash each file on its first candidate boundary, including failed reads.
        if [ -z "$head_blob" ]; then
          if ! { [ -f "$head_file" ] && head_blob=$(git hash-object --no-filters -- "$head_file" 2>/dev/null); }; then
            head_blob=invalid
          fi
        fi
        if [[ "$head_blob" == "$head_index"* && "$line" == ' '* ]] \
           && head_has_hunk_boundary "$head_file" "$previous_start" "$previous_count" \
                "$hunk_start" "${previous_last# }" "${line# }"; then
          old_proven="$carry_old"; new_proven="$carry_new"
        fi
        carry_old=0; carry_new=0
      fi
      if [[ "$line" == ' '*$'\r'* ]]; then
        # A context line can hide a YAML line break just as a changed line can.
        hunk_has_cr=1
        old_proven=0; new_proven=0
      fi
      last_body_line="$line"
    fi

    [[ "$line" == +++* ]] && continue
    [[ "$line" == ---[[:space:]]* ]] && continue

    # A lone CR is a YAML line break, so one changed diff line could carry a
    # second key this parser never examined. Only the trailing CR stripped above
    # is a line ending.
    if [[ "$line" == [+-]*$'\r'* ]]; then
      disqualify_lock "changed line contains a carriage return: ${line}"
      continue
    fi

    # A document separator means sections may repeat, which the completeness
    # reasoning does not cover. Distinguished from the diff's own file header
    # (`--- a/path`), which always carries a path after the marker.
    if [[ "$line" =~ ^[+\ -]---$ ]]; then
      disqualify_lock "multi-document lockfile is not supported"
      continue
    fi

    # A column-0 key inside the hunk body updates the section. Without this a
    # hunk that crosses a section boundary would keep parsing under the
    # previous section's rules — the catalogs:/overrides: adjacency case.
    if [[ "$line" =~ ^[+\ -]([A-Za-z][A-Za-z0-9]*:)[[:space:]]*$ ]] \
       || [[ "$line" =~ ^[+\ -]([A-Za-z][A-Za-z0-9]*:)[[:space:]] ]]; then
      set_section "${BASH_REMATCH[1]}"
      # A format-version change is always visible in the diff, because a
      # changed line appears in a hunk by definition. When absent, the format
      # did not change. Safe to clobber BASH_REMATCH here: set_section above
      # already consumed the section capture.
      if [ "$current_disposition" = "version" ] \
         && [[ "$line" =~ ^\+lockfileVersion:[[:space:]]*\'?([0-9.]+)\'?[[:space:]]*$ ]]; then
        declared="${BASH_REMATCH[1]}"
        case "$SUPPORTED_LOCKFILE_VERSIONS" in
          *$'\n'"$declared"$'\n'*) ;;
          *) disqualify_lock "unsupported lockfileVersion: $declared" ;;
        esac
      fi
      # A changed line that IS the section key still counts as a change under
      # that section (e.g. `-pnpmfileChecksum: sha256-AAAA`).
      if [[ "$line" =~ ^[+-] ]] && [ "$current_disposition" != "version" ]; then
        case "$current_disposition" in
          disqualify|unknown)
            disqualify_lock "change under unsupported lockfile section: $current_section"
            ;;
        esac
      fi
      continue
    fi

    if [ "$current_disposition" = "tier1" ]; then
      # Entry key line: a bare quoted-or-plain key with no value.
      if [[ "$line" =~ ^[+\ -][[:space:]]+\'?([^\':]+)\'?:[[:space:]]*$ ]]; then
        flush_entry "$entry_name" "$minus_ver" "$plus_ver" "$spec_changed"
        entry_name="${BASH_REMATCH[1]}"
        minus_ver=""; plus_ver=""; spec_changed=0
        continue
      fi
      if [[ "$line" =~ ^[+-][[:space:]]+specifier:[[:space:]]*(.*)$ ]]; then
        spec_changed=1
        continue
      fi
      if [[ "$line" =~ ^-[[:space:]]+version:[[:space:]]*(.*)$ ]]; then
        minus_ver="${BASH_REMATCH[1]}"
        continue
      fi
      if [[ "$line" =~ ^\+[[:space:]]+version:[[:space:]]*(.*)$ ]]; then
        plus_ver="${BASH_REMATCH[1]}"
        continue
      fi
      # Anything else that CHANGED under a tier-1 section is unaccounted for.
      # Falling through here is the §6.1 fail-open: it would clear the file with
      # an unexamined change. Context lines remain inert.
      if [[ "$line" =~ ^[+-] ]]; then
        disqualify_lock "unrecognized changed line under ${current_section}: ${line}"
      fi
      continue
    fi

    if [ "$current_disposition" = "tier2" ]; then
      # Package-key line: exactly pnpm's 2-space package indent. Deeper keys
      # (peerDependencies:, peerDependenciesMeta children) are metadata.
      # Each side's metadata belongs to the last key on THAT side, so track
      # whether the old-side owner (context or `-` key) and the new-side owner
      # (context or `+` key) changed. git can place a replaced entry's `-`
      # metadata after its `+` key, so a single last-key side is too strict.
      if [[ "$line" =~ ^([+\ -])\ \ \'?([^\'[:space:]]+)\'?:[[:space:]]*$ ]]; then
        case "${BASH_REMATCH[1]}" in
          -) tier2_old_changed=1; old_proven=1 ;;
          +) tier2_new_changed=1; new_proven=1 ;;
          *) reset_tier2_changes ;;
        esac
        if [ "${BASH_REMATCH[1]}" != "-" ]; then
          if split_package_key "${BASH_REMATCH[2]}"; then
            tier2_new_owner="$_pkg_name"$'\t'"$_pkg_version"
          else
            tier2_new_owner=""
          fi
        fi
        if [ "${BASH_REMATCH[1]}" = "+" ]; then
          if split_package_key "${BASH_REMATCH[2]}"; then
            emit_tier2 "$_pkg_name" "$_pkg_version"
          else
            disqualify_lock "unparseable package key under packages:: ${BASH_REMATCH[2]}"
          fi
        fi
        continue
      fi
      # After the diff marker, fewer than four spaces can introduce a
      # package or section. An unrecognized key (e.g. one with a trailing
      # comment) ends ownership proof on each side where the line appears.
      if [[ "$line" =~ $shallow_line_re ]]; then
        case "${BASH_REMATCH[1]}" in
          -) old_proven=0 ;;
          +) new_proven=0 ;;
          *) old_proven=0; new_proven=0 ;;
        esac
      fi
      # A deprecated: line does not move the tarball, so it is exempt under any
      # key. Safe because a changed resolution is its own changed line, which
      # still disqualifies below. Exactly 4 spaces: a peer dependency named
      # `deprecated` sits deeper and must still fail closed.
      if [[ "$line" =~ ^([+-])\ \ \ \ deprecated:[[:space:]] ]]; then
        if [ "${BASH_REMATCH[1]}" = "+" ]; then
          note_deprecated "$tier2_new_owner"
        fi
        continue
      fi
      # A changed metadata line is only accounted for when its owning package
      # key on the same side changed. Under a CONTEXT key it means the version
      # did not move but its tarball did. Fail closed.
      if [[ "$line" =~ ^([+-]) ]]; then
        if { [ "${BASH_REMATCH[1]}" = "-" ] && [ "$tier2_old_changed" -eq 0 ] && [ "$old_proven" -eq 0 ]; } \
           || { [ "${BASH_REMATCH[1]}" = "+" ] && [ "$tier2_new_changed" -eq 0 ] && [ "$new_proven" -eq 0 ]; }; then
          disqualify_lock "changed metadata for an unchanged package version under packages:: ${line}"
        fi
      fi
      continue
    fi

    # Any changed line under a disqualifying or unknown section fails the file.
    if [[ "$line" =~ ^[+-] ]]; then
      case "$current_disposition" in
        disqualify|unknown)
          disqualify_lock "change under unsupported lockfile section: ${current_section:-<none>}"
          continue
          ;;
      esac
    fi
  done <<< "$input"
  flush_entry "$entry_name" "$minus_ver" "$plus_ver" "$spec_changed"
  if [ ${#tier2_rows[@]} -gt "$TIER2_MAX_ENTRIES" ]; then
    disqualify_lock "tier-2 entries (${#tier2_rows[@]}) exceed cap of ${TIER2_MAX_ENTRIES}"
  fi
  return 0
}

pass1_lock
pass2_manifests

# A manifest cannot be corroborated without a parseable lockfile, so a
# disqualified or absent lockfile poisons every manifest in the diff.
if [ "$lock_verdict" != "clean" ]; then
  manifest_verdict="disqualified"
fi
if [ "$manifest_verdict" != "clean" ]; then
  lock_verdict="disqualified"
fi

case "$MODE" in
  deps)
    # `sort -u` over the whole line. NEVER `sort -k1,1 -u` — see Task 5.
    if [ "$lock_verdict" = "clean" ] && [ ${#tier1_rows[@]} -gt 0 ]; then
      printf '%s\n' "${tier1_rows[@]}" | sort -u
    fi
    ;;
  lockfile-entries)
    if [ "$lock_verdict" = "clean" ] && [ ${#tier2_rows[@]} -gt 0 ]; then
      printf '%s\n' "${tier2_rows[@]}" | sort -u
    fi
    ;;
  deprecated)
    if [ "$lock_verdict" = "clean" ]; then
      if [ ${#deprecated_rows[@]} -gt 0 ]; then
        printf '%s\n' "${deprecated_rows[@]}" | sort -u
      fi
      if [ "$deprecated_unnamed" -gt 0 ]; then
        printf '\t%s\n' "$deprecated_unnamed"
      fi
    fi
    ;;
  cleared-paths)
    if [ "$lock_verdict" = "clean" ]; then
      {
        [ -n "$lock_path" ] && printf '%s\n' "$lock_path"
        printf '%s' "$manifest_paths" | sed '/^$/d'
      } | sort -u
    fi
    ;;
esac

exit 0
