# Reusable Workflows

This directory hosts reusable workflows under `j7an/shared-workflows`. Consumers reference them via `uses: j7an/shared-workflows/.github/workflows/<file>@v4`.

> **Note:** `@v3` and `@v2` continue to work at their last-released revisions, but receive no further updates. See the root README's "v3 → v4 migration" section.

### Intentional floats

- Node stays within its configured major version.
- Trivy uses the action-managed default version, which moves with SHA-pinned action updates.
- diff-cover uses a supported version range; coverage tests verify its lower bound.
- pnpm is an updater target: selected releases undergo integrity verification before changing the package-manager pin.

## `pre-commit-autoupdate.yml`

Runs `pre-commit autoupdate` for consumer repos, detects changes to the
configured pre-commit config file, and opens a dependency-update pull request.
The workflow is `workflow_call`-only: each caller keeps its own schedule,
manual dispatch trigger, branch filters, and optional concurrency.

The runner path is language-neutral but uv-runner scoped. The consumer repo
needs a pre-commit config file (defaults to `.pre-commit-config.yaml` via
`config_path`); it does not need to be a Python or uv project because the
reusable workflow installs uv and runs `uvx`.

### Recommended App-token caller

Use this shape for repos with required checks or branch protection. The caller
repository must define `vars.RELEASE_BOT_APP_ID` and the
`RELEASE_BOT_PRIVATE_KEY` secret.

```yaml
name: Pre-commit Autoupdate

on:
  schedule:
    - cron: "0 8 * * 1"
  workflow_dispatch:

permissions: {}

concurrency:
  group: pre-commit-autoupdate
  cancel-in-progress: true

jobs:
  autoupdate:
    permissions:
      contents: read
    uses: j7an/shared-workflows/.github/workflows/pre-commit-autoupdate.yml@v4
    secrets:
      RELEASE_BOT_PRIVATE_KEY: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}
```

Pass the private key explicitly rather than using `secrets: inherit`. The App
token is minted inside the reusable workflow with contents and pull-request
write scopes, while the caller's automatic `GITHUB_TOKEN` remains read-only.

### Minimal GITHUB_TOKEN fallback caller

Use this shape only for repos that accept the trigger caveat or have no
required checks on the generated PRs.

```yaml
name: Pre-commit Autoupdate

on:
  schedule:
    - cron: "0 8 * * 1"
  workflow_dispatch:

permissions: {}

concurrency:
  group: pre-commit-autoupdate
  cancel-in-progress: true

jobs:
  autoupdate:
    permissions:
      contents: write
      pull-requests: write
    uses: j7an/shared-workflows/.github/workflows/pre-commit-autoupdate.yml@v4
```

No App var and no private-key secret are passed. If PR creation fails with a
403 in this mode, grant `contents: write` and `pull-requests: write` on the
caller job.

GITHUB_TOKEN-authored PRs may not trigger required CI automatically due to
GitHub's recursion guard. If checks do not start, close and reopen the PR or
push an empty commit. Prefer the App-token caller for repos with required
checks.

### Inputs

| Input | Type | Required | Default | Description |
|---|---|---|---|---|
| `config_path` | string | no | `.pre-commit-config.yaml` | File to check for changes and, when `restrict_paths` is true, the only path committed. |
| `branch` | string | no | `deps/pre-commit-autoupdate` | Pull request branch. |
| `title` | string | no | `deps: update pre-commit hooks` | Pull request title. |
| `commit_message` | string | no | `deps: update pre-commit hooks` | Commit message for hook updates. |
| `labels` | string | no | `dependencies` | Labels passed to `create-pull-request`. |
| `sign_commits` | boolean | no | `true` | Whether `create-pull-request` signs commits. |
| `restrict_paths` | boolean | no | `true` | When true, passes `add-paths: config_path` so only the pre-commit config is committed. |
| `pre_commit_version` | string | no | [Maintained pinned version](pre-commit-autoupdate.yml) | Pre-commit runner version. Defaults to a pinned version that `tool-pin-bump.yml` bumps automatically after a 7-day minimum release age; set `""` for latest. |

`delete-branch: true` is standardized by the reusable workflow, so recurring
automation branches are cleaned up after merge.

## `security-scan.yml`

Runs the shared security scanning baseline for sibling repos: CodeQL,
TruffleHog, Zizmor, Trivy, and OSV. The workflow is `workflow_call`-only; each
consumer keeps its own local `push`, `pull_request`, `schedule`, and optional
`merge_group` triggers in a thin caller.

### Caller permission ceiling

The caller job must grant the permission ceiling. The reusable workflow narrows
permissions per scanner job, but a called workflow cannot grant itself
permissions the caller withheld.

```yaml
permissions: {}

jobs:
  security:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: j7an/shared-workflows/.github/workflows/security-scan.yml@v4
```

### Inputs

| Input | Type | Required | Default | Description |
|---|---|---|---|---|
| `run_codeql` | boolean | no | `true` | Run CodeQL analysis. Set to `false` for repos using CodeQL default setup or another CodeQL workflow. |
| `run_trufflehog` | boolean | no | `true` | Run TruffleHog verified-secret scanning. |
| `run_zizmor` | boolean | no | `true` | Run Zizmor workflow analysis as a blocking gate; also uploads SARIF to the Security tab (category `zizmor`). |
| `run_trivy` | boolean | no | `true` | Run Trivy filesystem vulnerability scanning. |
| `run_osv_full` | boolean | no | `true` | Run OSV full scans on `push` and `schedule`. |
| `run_osv_pr` | boolean | no | `true` | Run OSV PR diff scans on `pull_request`. Never runs on `merge_group`. |
| `codeql_language` | string | no | `"python"` | Single CodeQL language token. Use `javascript-typescript` for Node callers. |
| `codeql_queries` | string | no | `"security-extended"` | CodeQL query suite. Use `+security-and-quality` to include quality queries. |
| `zizmor_online_audits` | boolean | no | `true` | Enable Zizmor online audits, including vulnerable-action checks. |
| `support_merge_group` | boolean | no | `false` | Allow general scanners on `merge_group`; unsupported `merge_group` callers fail closed. |

### Full caller

This is the full scanner bundle without merge queue support.

```yaml
name: Security Scanning

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  schedule:
    - cron: "0 6 * * 1"

concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true

permissions: {}

jobs:
  security:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: j7an/shared-workflows/.github/workflows/security-scan.yml@v4
```

Repos with a protected merge queue add the caller trigger and opt in to
`merge_group` scanning. If a caller triggers on `merge_group` without
`support_merge_group: true`, the reusable workflow fails closed instead of
silently reporting a green no-op run. OSV full remains limited to `push` and
`schedule`; OSV PR remains limited to `pull_request`, so do not require OSV
checks on `merge_group`.

```yaml
on:
  merge_group:
    branches: [main]

jobs:
  security:
    with:
      support_merge_group: true
```

Repos that want CodeQL's quality query set can also pass:

```yaml
jobs:
  security:
    with:
      codeql_queries: +security-and-quality
```

### Minimal caller

Use this shape for repos that want CodeQL, TruffleHog, Zizmor, and Trivy but do
not want OSV scans.

```yaml
name: Security

on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  schedule:
    - cron: "0 6 * * 1"

concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true

permissions: {}

jobs:
  security:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: j7an/shared-workflows/.github/workflows/security-scan.yml@v4
    with:
      run_osv_full: false
      run_osv_pr: false
```

### Node callers

For npm, pnpm, yarn, or bun repos, keep lockfiles committed and change only the
CodeQL language when CodeQL is enabled. Do not pass package-manager inputs to
this reusable workflow, because OSV and Trivy read committed manifests and lockfiles
directly:

```yaml
jobs:
  security:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: j7an/shared-workflows/.github/workflows/security-scan.yml@v4
    with:
      codeql_language: javascript-typescript
```

`npx` is an invocation style, not dependency metadata. OSV and Trivy scan
committed manifests and lockfiles such as `package-lock.json`,
`pnpm-lock.yaml`, `yarn.lock`, and text `bun.lock`. Older binary `bun.lockb`
is not part of the supported lockfile set.

### CodeQL default setup

Set `run_codeql: false` if the consumer repo uses GitHub CodeQL default setup
or another CodeQL workflow. GitHub rejects advanced-configuration CodeQL
analyses when default setup owns CodeQL processing for the repo.

### Required checks

Only require checks that actually run on the protected event. If a repo marks a
scanner job as required but disables that scanner, or requires OSV PR on an
event where OSV PR is intentionally skipped, GitHub can wait forever for an
expected check that will never report.

### Fork pull requests

Use `pull_request`, not `pull_request_target`, for this scanner workflow. Fork
PRs should not run untrusted code under a privileged token. GitHub may restrict
`security-events: write` on fork PRs, so SARIF upload from CodeQL, Zizmor, Trivy, and
OSV can be limited on those runs.

## `dependency-safety-non-bot-gate.yml`

Posts the required `dependency-safety / gate` commit status for pull requests
whose author is not `dependabot[bot]`. This is a status-only companion for
repos whose real `dependency-safety.yml` scanner caller is gated to
Dependabot-only.

The reusable workflow is `workflow_call`-only. The consumer keeps a
`pull_request` trigger in a tiny local wrapper. Fork PRs are not supported:
their read-only token cannot post the status. See the complete
[scanner and non-bot-gate pair](../../README.md#fork-prs-and-the-required-gate).

The wrapper must not check out code, pass `secrets: inherit`, install
dependencies, or run PR-authored files. The wrapper grants `statuses: write`;
the reusable workflow requests `statuses: write`; the status is posted to
`github.event.pull_request.head.sha` with context `dependency-safety / gate`.

## `tag-release.yml`

Computes the next semver tag from Conventional Commits since the last tag, optionally bumps version files, and pushes the new tag (which typically triggers a downstream release workflow).

### Inputs

| Input | Type | Required | Default | Description |
|---|---|---|---|---|
| `bump` | string | no | `auto` | Semver bump (`auto` / `patch` / `minor` / `major`). `auto` infers from Conventional Commits. |
| `tag-prefix` | string | no | `"v"` | Tag prefix. Use `"v"` for `v1.2.3`, `"tools/v"` for `tools/v1.2.3`, etc. Allowed chars: `[A-Za-z0-9._/-]`. |
| `version-bump-config` | string | no | `".version-bump.json"` | Version-bump config applied by this release. In a monorepo, pass one config per `tag-prefix`. See [Per-package configs](#per-package-configs-monorepos). |
| `paths` | string | no | `""` | Whitespace-separated repo-relative paths. When set, only commits touching them count toward `auto` bump inference, the empty-release check, and the summary's commit list. Empty counts every commit. Allowed chars per entry: `[A-Za-z0-9._/-]`. |

### Secrets

| Secret | Required | Purpose |
|---|---|---|
| `RELEASE_BOT_PRIVATE_KEY` | yes | GitHub App private key. App ID is read from `vars.RELEASE_BOT_APP_ID`. |

### Preview and approval

`Plan release` computes the exact proposed tag without a write token or access
to the Release Bot private key. It shows the source SHA, previous tag, inferred
and selected bump, reason, and included commits. The dependent
`Approve and create vX.Y.Z` job uses the fixed caller-owned `release`
environment, so every `auto`, `patch`, `minor`, and `major` release can be
approved or rejected after its exact tag is visible.

Approval binds to that source and matching-tag snapshot. If `main` or a
matching tag changes while approval is pending, the job fails before minting
the App token. Start a fresh dispatch; do not rerun the stale job.

Rejected, cancelled, or expired proposals create no tag. The reusable
workflow's `tag` output exposes only a successfully created tag and is set
only after the exact lightweight tag ref is created successfully. The reusable
workflow references `release`, but the caller remains responsible for
configuring that environment's reviewers, deployment branches, and secrets.

### Monorepo example (two release streams)

```yaml
# .github/workflows/release-plugin.yml — plugin stream (v*.*.*)
on:
  workflow_dispatch:
    inputs:
      bump: { type: choice, options: [auto, patch, minor, major], default: auto }

jobs:
  tag:
    permissions:
      contents: read
    uses: j7an/shared-workflows/.github/workflows/tag-release.yml@v4
    with:
      bump: ${{ inputs.bump }}
      # tag-prefix omitted → defaults to "v" → produces v1.2.3
    secrets:
      RELEASE_BOT_PRIVATE_KEY: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}
```

```yaml
# .github/workflows/release-tools.yml — tools stream (tools/v*.*.*)
on:
  workflow_dispatch:
    inputs:
      bump: { type: choice, options: [auto, patch, minor, major], default: auto }

jobs:
  tag:
    permissions:
      contents: read
    uses: j7an/shared-workflows/.github/workflows/tag-release.yml@v4
    with:
      bump: ${{ inputs.bump }}
      tag-prefix: "tools/v"   # produces tools/v0.1.0
    secrets:
      RELEASE_BOT_PRIVATE_KEY: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}
```

The two streams compute next-version independently — `tools/v` callers see only `tools/v*.*.*` tags when looking up the previous version, never `v*.*.*`.

### Version file bumping (`.version-bump.json`)

Immediately before tag creation, the workflow requires live `main` to match the
frozen tag target. After a version bump, a read that still returns the approved
pre-bump source is retried up to six reads, two seconds apart (ten seconds of
sleep total). A different commit, malformed response, or API failure stops the
run immediately; the no-bump path does not retry mismatches. Diagnostics report
the expected, observed, and approved source SHAs. Only reads are retried, never
branch updates or tag creation. This tolerates an old ref read without changing
the approved target; it does not make the read and tag creation atomic.

Optional. If the selected config (`version-bump-config`, default `.version-bump.json` at the repo root) exists, the workflow updates the listed JSON files with the new version *before* creating the tag. The bumped files are committed and pushed to `main` as a separate `chore(release): bump version files to <version>` commit. The new tag points at that commit.

If the selected config is absent, the bumper step is a no-op.

#### Per-package configs (monorepos)

A repository with several independently versioned packages keeps one config per package and passes it with the matching `tag-prefix`. A release then bumps, commits, and tags only the files that config lists, so `permissions/v0.2.0` never rewrites another package's manifest.

```yaml
# .github/workflows/release-permissions.yml — permissions stream (permissions/v*.*.*)
jobs:
  tag:
    permissions:
      contents: read
    uses: j7an/shared-workflows/.github/workflows/tag-release.yml@v4
    with:
      bump: ${{ inputs.bump }}
      tag-prefix: "permissions/v"
      version-bump-config: ".version-bump.permissions.json"
      paths: "packages/permissions"
    secrets:
      RELEASE_BOT_PRIVATE_KEY: ${{ secrets.RELEASE_BOT_PRIVATE_KEY }}
```

```json
{ "files": [ { "path": "packages/permissions/package.json", "field": "version" } ] }
```

Entry `path` values are always relative to the repository root, wherever the config file lives.

Pass `paths` so that only the package's own commits drive its release. Without it, a `feat(b)` commit bumps package A by a minor version, and package B's release bump commit alone makes A look releasable. List any shared root files that change the package's build output (for example `paths: "packages/permissions tsconfig.base.json"`).

The config path must be relative to the repository root, contain no `..` segment, end in `.json`, and not be a symlink. Its canonical location must stay inside the checkout. A path that breaks this contract fails the bump step before any file is read or changed and before `main` moves. When recovering from a partial failure, re-dispatch with the same `version-bump-config` as the failed run.

#### Schema

```json
{
  "files": [
    { "path": "<relative-path>", "field": "<top-level-key>" },
    { "path": "<relative-path>", "path_expr": "<jq-path>" }
  ]
}
```

Each entry must contain exactly one of `field` or `path_expr` (mutually exclusive).

| Key | Purpose |
|---|---|
| `path` | Path relative to repo root. Must end in `.json`. Absolute paths and `..` traversal rejected. |
| `field` | Top-level key to update. Shorthand for `path_expr: ".<field>"`. Any string value safe (passed to jq as a literal). |
| `path_expr` | jq-style path expression. Validated against a strict allowlist before use — see "Allowed path_expr syntax" below. |

#### Examples

**Top-level field (legacy form):**

```json
{ "files": [ { "path": "package.json", "field": "version" } ] }
```

**Nested path — same file, multiple locations:**

```json
{
  "files": [
    { "path": "server.json", "path_expr": ".version" },
    { "path": "server.json", "path_expr": ".packages[0].version" }
  ]
}
```

**Scoped or hyphenated dependency keys** (npm, Composer, Helm):

```json
{
  "files": [
    { "path": "package.json", "path_expr": ".dependencies[\"@scope/pkg\"].version" }
  ]
}
```

**Update every element of an array** (jq's `[]` iterator):

```json
{
  "files": [
    { "path": "server.json", "path_expr": ".packages[].version" }
  ]
}
```

#### Allowed `path_expr` syntax

- `.identifier` — top-level key (`.version`, `._private`)
- `.identifier.identifier` — nested key (`.metadata.semver`)
- `.identifier[N]` — non-negative integer index (`.packages[0]`)
- `.identifier["string-key"]` — bracket-quoted string key (`.dependencies["@scope/pkg"]`). Content allowlist: letters, digits, `.`, `_`, `@`, `/`, `-`. Covers npm scoped packages, Composer `vendor/package`, Helm kebab-case values.
- `.identifier[]` — jq iterator; updates every element of an array (`.packages[].version` sets `.version` on every package entry)
- Combinations (`.packages[0].version`, `.foo.bar[2].baz`, `.dependencies["lodash.debounce"].version`, `.packages[].version`)

The first segment must be `.identifier`. Identifiers follow `[A-Za-z_][A-Za-z0-9_]*`. Bracket-quoted string keys and the `[]` iterator can appear anywhere after the first segment.

#### Rejected syntax (security boundary)

The validator rejects pipes (`|`), JSONPath-style wildcards (`[*]`), slices (`[2:5]`), negative indices (`[-1]`), recursive descent (`..`), variable references (`$ENV`), format strings (`@sh`), parens, arithmetic, dot-quoted keys (`."weird-key"`), leading-bracket keys at the root (`.["key"]`), and single-quoted keys (`['key']`). Empty or whitespace-containing quoted keys (`[""]`, `["a b"]`) are also rejected. Path expressions originate from repo-committed config but are still validated as a defense-in-depth measure.

**Note on `[*]` vs. `[]`:** jq's iterate-all operator is `[]`, not `[*]` (the latter is JSONPath, not jq). Use `.packages[].version` to update every element's `.version` (or `.foo[]` in general).

#### Step summary

The workflow run summary names the applied config and includes a per-entry table:

| File | Path | Version | Status |
|---|---|---|---|
| `server.json` | `.version` | `0.8.1` -> `0.10.0` | updated |
| `server.json` | `.packages[0].version` | `0.8.1` -> `0.10.0` | updated |
| `package.json` | `.version` | `0.10.0` | already up to date |

## `publish-npm.yml`

Builds one npm tarball with `npm pack --json`, publishes that verified tarball
to npm through npm trusted publishing, verifies registry visibility, optionally
runs a caller-owned install check, and creates or updates a GitHub Release with
the same `*.tgz` attached.

### Trusted Publishing status

This reusable workflow is intentionally supported for npm trusted publishing
under npm's current GitHub Actions semantics.

This differs from the PyPI guidance below. PyPI currently does not authorize a
cross-repo reusable workflow as the Trusted Publisher workflow, so new PyPI
package repos should use the caller-owned template. npm validates the caller
workflow filename for `workflow_call` releases, not the reusable workflow that
contains the `npm publish` command. That means each package repo configures npm
trusted publishing against its own caller workflow, while the shared publish
logic can live in `j7an/shared-workflows`.

If npm changes this validation model to require the workflow containing
`npm publish`, revisit this workflow and move npm publishing to a caller-owned
template.

### Inputs

| Input | Type | Required | Default | Description |
|---|---|---|---|---|
| `tag` | string | yes | - | Semver tag to publish, such as `v1.2.3`. |
| `package-name` | string | yes | - | npm package name used for registry verification. |
| `package-dir` | string | no | `"."` | Directory of the package to publish, relative to the repository root. Must stay inside the checkout: absolute paths, `..` segments and control characters are rejected. |
| `pack-command` | string | no | `npm pack --json` | Command run from `package-dir`. Must produce exactly one tarball there and JSON metadata on stdout. |
| `test-command` | string | no | `""` | Optional pre-pack command run in the caller checkout. |
| `pack-contents-script` | string | no | `""` | Optional script run as `sh <script> <metadata-path>` after packing; `<metadata-path>` is `pack.json` for a root package, `<package-dir>/pack.json` otherwise. |
| `verify-command` | string | no | `""` | Optional post-registry verification command run with `PACKAGE` and `VERSION` in the environment. |
| `paths` | string | no | `""` | Whitespace-separated repo-relative paths. When set, the GitHub Release notes list only PRs that touched them. See [Release notes in a monorepo](#release-notes-in-a-monorepo). |

If `npm pack` depends on installed dependencies, generated files, or lifecycle
scripts such as `prepare` or `prepack`, include the required setup in
`test-command`, for example `npm ci && npm test && npm run build`. The reusable
workflow does not run `npm ci` by default because not every npm package uses a
lockfile or a build step.

### Working directories

`test-command` runs from the repository root, so a monorepo caller can run a
workspace-wide install and a filtered test run in one command.
`pack-contents-script` is repository-root-relative, is invoked from the
repository root, and receives a repository-root-relative metadata path as its
first argument — `pack.json` for a root package, `<package-dir>/pack.json`
otherwise. Read it from `$1` rather than hardcoding it.

`pack-command` runs from `package-dir`, exactly once. Pack metadata is written
outside the checkout and copied back only after the tarball is sealed, so it
cannot be packed into a package that does not declare a `files` allowlist.

### Scope

This workflow publishes one package per invocation. A repository with several
independently versioned packages calls it once per package, and each package
needs its own `tag-release.yml` `tag-prefix`, such as `permissions/v`, so the
tags never collide. Configure a trusted publisher separately for every npm
package, using the actual calling workflow filename, the `npm` environment and
the `npm publish` allowed action. Both the caller and this reusable workflow
need `id-token: write`.

### Release notes in a monorepo

By default the GitHub Release uses GitHub's generated notes unchanged. Those
list every PR merged between the previous tag and this one across the whole
repository, and with no explicit base GitHub starts from the newest release in
any tag stream, not just this package's.

Set `paths` to the same value as the package's `tag-release.yml` `paths` to
scope the notes:

- The previous tag is the nearest earlier tag with the same prefix in the
  tag's own history (for `permissions/v0.3.0`, the closest `permissions/v*`
  tag it descends from), so the range is exactly what this release adds. A
  stable release skips prereleases, so its notes cover everything since the
  previous stable release.
- Only PR lines whose number appears in `git log <previous>..<tag> -- <paths>`
  are kept, along with the Full Changelog link. Sections left empty, such as
  New Contributors, are dropped. If no PR matches, the notes say so.
- The first release in a stream has no previous tag GitHub can be given, so its
  notes say it is the first release and link the tag's commit history. Edit
  them by hand if you want more.

PR numbers are read from the `(#N)` GitHub appends to squash-merge commit
subjects, so this needs squash merging. Entries must match `[A-Za-z0-9._/-]+`
and stay inside the repository; the workflow rejects anything else before
publishing. Whitespace-only `paths` counts as empty.

### pnpm workspaces

`npm pack` does not resolve the `workspace:` or `catalog:` protocols: in
practice it seals them into the tarball unchanged and exits successfully,
producing a package that installs for nobody. `pnpm pack` rewrites both to
registry-resolvable versions, so pnpm callers should:

- pin `packageManager` in the repository root manifest;
- run a frozen install before packing, in `test-command`;
- set `pack-command: pnpm pack --json`.

### What the pre-upload guard checks

Before uploading, the workflow reads the sealed manifest out of the tarball and
fails if the packed name or version is not what was requested — a `prepack` or
`prepare` script can rewrite `package.json` after the initial check — or if any
`dependencies`, `optionalDependencies` or `peerDependencies` entry uses a
local-path or workspace protocol. `devDependencies` are not checked, since
consumers never install them.

The guard matches a protocol prefix against a default-deny allowlist: anything
outside npm's non-local resolution protocols — `npm:`, the `git:` family,
`http:`/`https:` tarballs and the `github:`, `gitlab:`, `bitbucket:` and
`gist:` shortcuts — is rejected, including the `workspace:`, `catalog:`,
`link:`, `portal:`, `patch:`, `file:` and `git+file:` classes. A specifier
carrying no protocol at all but starting with `.`, `/` or `~/` is rejected
too: npm reads `../core` as a local directory, exactly as it reads
`file:../core`. It does not certify that a surviving specifier resolves. A
malformed but allowed-prefix specifier such as `npm:` will pass this check and
fail at install time.

### Caller setup

The caller workflow must grant:

```yaml
permissions:
  contents: write
  id-token: write
```

Configure the npm trusted publisher in the package settings, not in this repo:

- Repository: the package repo, for example `j7an/superpowers-wrapper`
- Workflow filename: the workflow filename in the package repo, for example
  `release.yml`
- Environment: `npm`
- Allowed actions: `npm publish` only, not `npm stage publish`

npm trusted publishing requires npm CLI `>= 11.5.1`; the reusable workflow
enforces that floor before publishing. Do not pass `--provenance` or set
`NPM_CONFIG_PROVENANCE`. npm generates provenance automatically for a public
package published from a public repository through trusted publishing.

Provenance generation requires the manifest's `repository.url` field to
exactly match the GitHub repository publishing it, so the publish fails if it
does not. For a monorepo package, `repository.directory` should also be set to
the package's `package-dir`, for example `packages/permissions`; npm does not
require it, but it is what identifies which workspace the package came from.

### Example caller

```yaml
name: Publish npm

on:
  push:
    tags:
      - "v*.*.*"

permissions:
  contents: write
  id-token: write

jobs:
  publish:
    uses: j7an/shared-workflows/.github/workflows/publish-npm.yml@v4
    with:
      tag: ${{ github.ref_name }}
      package-name: superpowers-wrapper
      test-command: sh tests/run.sh
      pack-contents-script: tests/assert_pack_contents.sh
      verify-command: |
        OUT=$(npx --yes "${PACKAGE}@${VERSION}" --version)
        test "$OUT" = "$VERSION"
```

For packages without a CLI or install smoke test, omit `verify-command`. The
workflow still verifies that `npm view <package>@<version> version` returns
success before creating the GitHub Release.

### Example caller: monorepo package

```yaml
name: Publish npm

on:
  push:
    tags:
      - "permissions/v*.*.*"

permissions:
  contents: write
  id-token: write

jobs:
  publish:
    uses: j7an/shared-workflows/.github/workflows/publish-npm.yml@v4
    with:
      tag: ${{ github.ref_name }}
      package-name: "@pi-kit/permissions"
      package-dir: packages/permissions
      test-command: pnpm install --frozen-lockfile && pnpm test
      pack-command: pnpm pack --json
      paths: packages/permissions packages/shared
```

The workspace package's manifest should also carry a `repository.directory`
field, so its `repository.url` matches the GitHub repository while still
identifying which workspace it publishes:

```json
{
  "repository": {
    "type": "git",
    "url": "https://github.com/j7an/pi-kit.git",
    "directory": "packages/permissions"
  }
}
```

## `publish-pypi.yml`

This reusable workflow has been removed. Use the
[caller-owned PyPI Trusted Publishing template](#caller-owned-pypi-trusted-publishing-template)
below; publishing jobs run in the package repository, which owns their Trusted
Publisher configuration. Existing immutable release refs retain the older file.

## Caller-owned PyPI Trusted Publishing template

Use this pattern in each package repo that publishes to TestPyPI and PyPI with
Trusted Publishing. The caller repo owns the workflow identity, GitHub
Environments, PyPI Trusted Publisher records, and any package-specific jobs.

### One-time package setup

- Claim the package name on [PyPI](https://pypi.org/) and
  [TestPyPI](https://test.pypi.org/).
- Create GitHub Environments `testpypi` and `pypi` in the package repo.
- Configure PyPI Trusted Publisher for the package repo, the workflow path of
  the caller-owned release workflow, and environment `pypi`.
- Configure TestPyPI Trusted Publisher for the package repo, the same workflow
  path, and environment `testpypi`.
- Copy `scripts/derive-published-version.sh` and
  `scripts/classify-prerelease.sh` into the package repo, or embed their bodies
  directly in the local workflow steps.

Use normalized tag tails such as `v1.2.3`, `tools/v1.2.3`, `v1.2.3rc1`, or
`tools/v1.2.3rc1`. Do not tag prereleases as `v1.2.3-rc1`; the build guard
requires the tag tail to exactly equal the normalized version emitted by the
wheel.

The standard trigger shown below matches only plain tags (`v*.*.*`). If your
tag stream is path-prefixed (for example `tools/v`), add the matching trigger
pattern (for example `tools/v*.*.*`) so pushes to `tools/v1.2.3` trigger this
release workflow.

### Standard release workflow

```yaml
name: Release Python Package

on:
  push:
    tags:
      - 'v*.*.*'   # for plain tags like `v1.2.3`

permissions:
  contents: read

concurrency:
  group: pypi-release-${{ github.ref_name }}
  cancel-in-progress: false

env:
  PACKAGE_NAME: example-pkg
  PACKAGE_DIR: .
  VERIFY_PYTHON: "3.13"
  VERIFY_COMMAND: example-pkg --version
  DRAFT_RELEASE: "true"
  ATTACH_ASSETS: "true"

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit

      - name: Checkout at tag
        uses: actions/checkout@9c091bb21b7c1c1d1991bb908d89e4e9dddfe3e0 # v7.0.0
        with:
          ref: ${{ github.ref_name }}
          fetch-depth: 0

      - name: Verify tag is ancestor of main
        env:
          TAG: ${{ github.ref_name }}
        run: |
          TAG_SHA=$(git rev-list -n1 "$TAG")
          git fetch origin main
          if ! git merge-base --is-ancestor "$TAG_SHA" origin/main; then
            echo "::error::Tag ${TAG} (${TAG_SHA}) is not an ancestor of origin/main"
            exit 1
          fi

      - name: Set up uv
        uses: astral-sh/setup-uv@fac544c07dec837d0ccb6301d7b5580bf5edae39 # v8.2.0

      - name: Build wheel and sdist
        working-directory: ${{ env.PACKAGE_DIR }}
        run: uv build

      - name: Verify built version matches tag
        env:
          TAG: ${{ github.ref_name }}
        run: bash scripts/derive-published-version.sh "${PACKAGE_DIR}/dist" "$TAG"

      - name: Upload dist artifact
        uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        with:
          name: pypi-dist
          path: ${{ env.PACKAGE_DIR }}/dist/
          if-no-files-found: error
          retention-days: 7

  publish-testpypi:
    needs: build
    runs-on: ubuntu-latest
    environment:
      name: testpypi
      url: https://test.pypi.org/p/example-pkg
    permissions:
      id-token: write
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit

      - name: Download dist artifact
        uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1
        with:
          name: pypi-dist
          path: dist/

      - name: Publish to TestPyPI
        uses: pypa/gh-action-pypi-publish@cef221092ed1bacb1cc03d23a2d87d1d172e277b # v1.14.0
        with:
          repository-url: https://test.pypi.org/legacy/
          packages-dir: dist/
          skip-existing: false

  verify-testpypi:
    needs: publish-testpypi
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit

      - name: Set up uv
        uses: astral-sh/setup-uv@fac544c07dec837d0ccb6301d7b5580bf5edae39 # v8.2.0

      - name: Verify install from TestPyPI
        env:
          PACKAGE_NAME: ${{ env.PACKAGE_NAME }}
          VERIFY_PYTHON: ${{ env.VERIFY_PYTHON }}
          VERIFY_COMMAND: ${{ env.VERIFY_COMMAND }}
          VERSION_TAG: ${{ github.ref_name }}
        run: |
          VERSION="${VERSION_TAG##*/}"
          VERSION="${VERSION#v}"
          if ! printf '%s' "$VERIFY_PYTHON" | grep -qE '^[0-9]+(\.[0-9]+){1,2}$'; then
            echo "::error::VERIFY_PYTHON must be a version like 3.13 or 3.13.2, got '$VERIFY_PYTHON'"
            exit 1
          fi
          if ! printf '%s' "$PACKAGE_NAME" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]*$'; then
            echo "::error::PACKAGE_NAME contains characters that cannot be safely written to pyproject.toml: '$PACKAGE_NAME'"
            exit 1
          fi
          echo "Verifying TestPyPI install of ${PACKAGE_NAME}==${VERSION} with Python ${VERIFY_PYTHON}"

          INSTALLED=false
          ATTEMPT=0
          for SLEEP_SECONDS in 30 60 90 120 150; do
            ATTEMPT=$((ATTEMPT + 1))
            echo "Attempt ${ATTEMPT}/5: sleeping ${SLEEP_SECONDS}s before install..."
            sleep "$SLEEP_SECONDS"
            rm -rf .verify
            mkdir -p .verify
            cat > .verify/pyproject.toml <<EOF
          [project]
          name = "testpypi-verify"
          version = "0.0.0"
          requires-python = ">=${VERIFY_PYTHON}"
          dependencies = [
            "${PACKAGE_NAME}==${VERSION}",
          ]

          [tool.uv.sources]
          "${PACKAGE_NAME}" = { index = "testpypi" }

          [[tool.uv.index]]
          name = "testpypi"
          url = "https://test.pypi.org/simple/"
          explicit = true
          EOF
            if (cd .verify && uv sync --python "$VERIFY_PYTHON" --refresh-package "$PACKAGE_NAME"); then
              INSTALLED=true
              break
            fi
            echo "Attempt ${ATTEMPT} failed; retrying."
          done

          if [ "$INSTALLED" != "true" ]; then
            echo "::error::TestPyPI install verification failed after 5 attempts"
            exit 1
          fi

          if [ -n "${VERIFY_COMMAND:-}" ]; then
            if ! VERIFY_OUTPUT=$(cd .verify && uv run --no-sync bash -euo pipefail -c "$VERIFY_COMMAND" 2>&1); then
              printf '%s\n' "$VERIFY_OUTPUT"
              echo "::error::Verification command failed"
              exit 1
            fi
            printf '%s\n' "$VERIFY_OUTPUT"
            case "$VERIFY_OUTPUT" in
              *"$VERSION"*) ;;
              *)
                echo "::error::Verification command output did not contain version '${VERSION}'"
                exit 1
                ;;
            esac
          fi

  publish-pypi:
    needs: verify-testpypi
    runs-on: ubuntu-latest
    environment:
      name: pypi
      url: https://pypi.org/p/example-pkg
    permissions:
      id-token: write
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit

      - name: Download dist artifact
        uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1
        with:
          name: pypi-dist
          path: dist/

      - name: Publish to PyPI
        uses: pypa/gh-action-pypi-publish@cef221092ed1bacb1cc03d23a2d87d1d172e277b # v1.14.0
        with:
          packages-dir: dist/

  github-release:
    needs: publish-pypi
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit

      - name: Checkout at tag
        uses: actions/checkout@9c091bb21b7c1c1d1991bb908d89e4e9dddfe3e0 # v7.0.0
        with:
          ref: ${{ github.ref_name }}

      - name: Download dist artifact
        if: env.ATTACH_ASSETS == 'true'
        uses: actions/download-artifact@3e5f45b2cfb9172054b4087a40e8e0b5a5461e7c # v8.0.1
        with:
          name: pypi-dist
          path: dist/

      - name: Create GitHub Release
        env:
          GH_TOKEN: ${{ github.token }}
          TAG: ${{ github.ref_name }}
          VERSION_TAG: ${{ github.ref_name }}
        run: |
          VERSION="${VERSION_TAG##*/}"
          VERSION="${VERSION#v}"
          IS_PRERELEASE=$(bash scripts/classify-prerelease.sh "$VERSION")

          ARGS=( "$TAG" --generate-notes --title "$TAG" )
          if [ "$IS_PRERELEASE" = "true" ]; then
            ARGS+=( --prerelease )
          fi
          if [ "$DRAFT_RELEASE" = "true" ]; then
            ARGS+=( --draft )
          fi
          if [ "$ATTACH_ASSETS" = "true" ]; then
            ARGS+=( dist/*.whl dist/*.tar.gz )
          fi

          gh release create "${ARGS[@]}"
  ```

TestPyPI install verification uses the explicit `VERIFY_PYTHON` version. Set it to a
Python version supported by the package under test.

The template writes an ephemeral `.verify/pyproject.toml` and pins only the package
under test to TestPyPI with an explicit uv source. Normal dependencies continue to
resolve from PyPI. Do not replace this with the pip-interface multi-index pattern;
that pattern prioritizes extra indexes over the default index, which is not the
intended source policy here.

Set TestPyPI `skip-existing: true` only when rerun ergonomics are worth the
freshness tradeoff: enabling it can let verification install an old same-version
artifact already present on TestPyPI. Do not set `skip-existing` on the
production PyPI publish step.

The verification command is caller-controlled shell text. Pass it through
`env:` and execute it intentionally with
`bash -euo pipefail -c "$VERIFY_COMMAND"`; it must never be interpolated
directly into `run:`.

### Add a pre-publish CI gate


For packages that run tests before publishing, add a local `test` job and make
`build` depend on it:

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - name: Harden runner
        uses: step-security/harden-runner@9af89fc71515a100421586dfdb3dc9c984fbf411 # v2.19.4
        with:
          egress-policy: audit
      - uses: actions/checkout@9c091bb21b7c1c1d1991bb908d89e4e9dddfe3e0 # v7.0.0
      - uses: astral-sh/setup-uv@fac544c07dec837d0ccb6301d7b5580bf5edae39 # v8.2.0
      - run: uv run ruff check .
      - run: uv run mypy .
      - run: uv run pytest

  build:
    needs: test
```

### Migration parity table

| To reproduce this behavior | Template setting |
|---|---|
| Release stays a draft for human publish | Set `DRAFT_RELEASE: "true"` so `gh release create` receives `--draft`. |
| Post-install runs console script and asserts version | Set `VERIFY_COMMAND`, for example `example-pkg --version`. |
| TestPyPI re-upload is skipped for reruns | Set TestPyPI `skip-existing: true`, acknowledging the freshness tradeoff. |
| Install verification targets the package name | Set `PACKAGE_NAME` to the PyPI/TestPyPI distribution name. |
| Deployment UI links are preserved | Set caller-local `environment.url` values on `publish-testpypi` and `publish-pypi`. |
| MCP Registry publish runs after package release | Keep a caller-local MCP job gated on `github-release` success. |

MCP Registry publishing remains caller-local. A package such as `nexus-mcp`
should keep its MCP job in the package repo with its own `id-token: write`
permission and gate it on the local release workflow result.

### Recovery from a failed publish

PyPI never lets you re-publish the same version, even after deletion. If a
publish fails:

- **TestPyPI fail, PyPI not yet attempted:** fix the issue, then tag a new
  prerelease or intentionally rerun with TestPyPI `skip-existing: true` when
  the existing TestPyPI artifact is the artifact you meant to verify.
- **PyPI fail after TestPyPI success:** re-run the failed job from the Actions
  UI if the failure was transient. If the version was rejected as already
  existing, tag a new patch or prerelease.
- **GitHub release fail after PyPI success:** the package is live on PyPI.
  Create or repair the release with the first-party `gh` CLI. `gh release
  create` fails loudly when the release already exists.
