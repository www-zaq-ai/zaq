# Workflows

## Git Branching Strategy

### Branch Hierarchy

1. `feature/` branches → Code review + Unit tests → merge into `main`
2. `hotfix/` branches → Urgent post-release fixes → merge into `main`
3. `main` branch → Stable source of truth → release PR/tag → Docker image + docs update

### Branch Naming

- `feature/description`
- `feature/issue-123-description`
- `hotfix/description`

### Current Branch Check

Before creating any PR, verify:

- Is this a feature/fix? → Use `feature/*` and target `main`
- Is this an urgent post-release patch? → Use `hotfix/*` and target `main`
- Is this a versioned release? → Managed by `release-please` from `main`

### AI Agent Rules

- **NEVER** push directly to `main` — all changes must go through a Pull Request
- **ALWAYS** target `main` for feature and hotfix PRs

---

## Semantic Versioning for Commits and PR Names

All commits and PR titles MUST follow [Conventional Commits](https://www.conventionalcommits.org/).

**Format:** `<type>(<scope>): <description>`

| Type        | When to use                             | Version bump |
| ----------- | --------------------------------------- | ------------ |
| `feat:`     | New features                            | MINOR        |
| `fix:`      | Bug fixes                               | PATCH        |
| `docs:`     | Documentation changes                   | —            |
| `style:`    | Code style changes (formatting)         | —            |
| `refactor:` | Code refactoring                        | —            |
| `perf:`     | Performance improvements                | —            |
| `test:`     | Adding or updating tests                | —            |
| `chore:`    | Build process or auxiliary tool changes | —            |

**Examples:**

```
feat(auth): add OAuth2 login support
fix(api): resolve null pointer in user endpoint
docs(readme): update installation instructions
```

**Breaking changes** — add `!` after the type or include `BREAKING CHANGE:` in the footer:

```
feat(api)!: remove deprecated v1 endpoints
```

---

## Bugfix Workflow (MANDATORY)

Follow this for every bug — no exceptions:

1. Write or update an automated test that reproduces the bug.
2. Fix the code and confirm the new/updated test passes.
3. Iterate on the fix until the reproducing test passes reliably.
4. Check code standards with `mix credo --strict`.
5. Read and follow the [validation lifecycle](WORKFLOW_AGENT.md#phase-4--validate), including issue checks, E2E and final approval gates.

---

## PR Workflow

1. Follow [workflow orientation](WORKFLOW_AGENT.md#phase-1--orient) before starting.
2. Implement the change.
3. Complete the [issue validation checks](WORKFLOW_AGENT.md#unit-validation).
4. Open a PR with a clear description referencing the task or Beadwork issue(s).
5. Respond to review feedback, then follow [coverage and final approval](WORKFLOW_AGENT.md#phase-6--coverage-and-merge); merge only when approved and authorized.
6. Update relevant docs if behavior or architecture changed.
7. If the task is planned in Beadwork, keep issue status and notes updated as progress is made.

### PR validation and rollout

Elixir CI and E2E start for every PR and merge group. The CI selection job
compares the cumulative PR changes against the merge base and unions their
validation needs. Ambiguous diffs or unmapped paths select all suites under
the current browser profile.
Security workflows keep their existing event rules. The merge queue always
runs the full Elixir checks and the Chromium journey suite.

PRs default to shadow mode for suite selection: every suite runs, with full
Chromium journeys and Firefox/WebKit UI parity. Review the candidate summaries and
[browser reports](e2e-testing.md#playwright-browser-profiles) against full
results. Nightly runs cover the journeys outside Firefox/WebKit parity.

The candidate uses cumulative PR changes and the tested merge, including deleted
files at their old paths. If the event base and tested merge base differ, both
must be on the same verified first-parent history. Unverified diffs trigger a
full-validation fallback.

Policy v1 combines worker coverage for every changed path. A verified
release-metadata change keeps all Elixir checks and Chromium and can omit
Firefox and WebKit from the candidate when the PR uses the parity profile.
Dependency changes or other edits to `mix.exs` keep full validation.

After approval, maintainers can enable cumulative selection with the repository
Actions variable `ZAQ_CI_VALIDATION_MODE=impact`. Set it to `full` to restore
all suites on new PR runs. Set `ZAQ_PR_BROWSER_PROFILE=full` separately to
restore full Firefox and WebKit coverage on PRs. Required check names stay the same; planned
skips pass only when the corresponding worker was actually skipped. New commits
still need new checks; this selection does not reuse past results.

#### Reviewing CI shadow data

The [CI Performance dashboard](https://www-zaq-ai.github.io/zaq/ci/) shows the
last 90 days of PR workflow runs. Compare projected runner minutes by OS,
observed workflow elapsed time, missing evidence, and failures the candidate
would have omitted. The report distinguishes changes that require full validation
by policy from fallbacks caused by unmapped paths or unverified diffs. Historical
timings remain visible; only live v1 candidates count toward readiness. Review at
least 100 representative PR revisions over two weeks and investigate omitted
failures before approving selective execution.

PR selection jobs upload `ci-impact-evidence-<attempt>` artifacts retained for
up to 90 days. Download an individual report from the Actions run, or run
`gh run download RUN_ID -n ci-impact-evidence-1` for the first attempt.
The hourly **CI metrics** workflow on `main` combines those reports with
GitHub job outcomes and timing. Run it manually to backfill up to 90 days of
available artifacts. The public `ci-metrics` branch keeps sanitized monthly JSON
under `records/` and a rolling `dashboard.json`. Raw reports, changed paths,
failure logs and traces are excluded from the published data.

To compare a candidate policy against the same observed jobs, run
`node .github/scripts/ci-impact/replay.cjs <ci-metrics records directory> [as-of timestamp]`
from a repository checkout. Set `GITHUB_REPOSITORY` and provide `GITHUB_TOKEN`
with Actions read access. Replay uses unexpired evidence artifacts and counts
missing or invalid evidence separately. Version-only changes and diffs the
original planner could not verify need their Git objects available locally.
Replay prints projections to stdout without changing the saved observations.

The **Publish GitHub Pages** workflow deploys the dashboard from `main`
alongside the latest stable release's documentation. It runs when dashboard
files change on `main` or a stable release is published. To redeploy, run the
workflow manually on `main`. The dashboard fetches the published JSON directly,
so hourly metrics updates do not need a Pages deployment. Optional
`ZAQ_CI_LINUX_USD_PER_MINUTE` and `ZAQ_CI_MACOS_USD_PER_MINUTE` Actions variables
attach cost estimates; without them, the dashboard reports runner minutes.

---

## Planning in Beadwork

For complex or multi-step tasks, check existing Beadwork issues before starting.
If no planning issues exist, create them before writing any code.

- Lightweight planning for small changes can stay in the PR description
- Planned complex work is tracked in Beadwork issues (at least one issue per planned step; split further when needed)
- Prefix each planned issue title with `[{issueId}]`
- Link issue dependencies to encode step order and blockers
- Known shortcuts and deferred work remain tracked in `docs/exec-plans/tech-debt-tracker.md`

---

## Releases

Releases are automated through a release PR gate using [release-please](https://github.com/googleapis/release-please-action). The authoritative automation is [`.github/workflows/release.yml`](../.github/workflows/release.yml), with [release configuration](../release-please-config.json) and the [version manifest](../.release-please-manifest.json).

- Feature and hotfix PRs target `main` and use Conventional Commit titles.
- Merges update or create a release PR rather than immediately publishing a release.
- Merging the release PR updates the version in `mix.exs`, creates the tag, and publishes the GitHub Release.
- The release workflow builds container images and publishes documentation. See [published image tags](operations/deployment.md#published-container-images).

### Pre-release images

On `main`, the Release workflow publishes an RC to GHCR when release-please has a
proposal and the push did not publish a stable release. It waits for five quiet
minutes and skips superseded pushes. `:rc` points to the latest verified RC
promoted from `main`.

For a beta, open **Actions → Release → Run workflow**, leave **Use workflow
from** on `main`, select `beta`, and enter the repository branch under
**Repository branch to build**. The run summary includes the exact image tag and
source commit. A manual beta never moves `:rc`, even if the source is `main`.
The `stable` mode runs the usual release-please workflow on demand.

Release-please proposes the upcoming stable version. For example, after
`v0.19.1`, a fix produces `v0.19.2-rc.1` on `main`; a manual branch with a
feature produces `v0.20.0-beta.1`. Numbering is independent per version and
channel. Candidates don't publish Git tags, GitHub Releases, or stable aliases.

Cleanup keeps the newest three RCs and the newest three betas, plus all
candidates aged seven days or less. Stable tags, aliases, and referenced manifests
are protected. Cleanup runs daily and after publication. Choose `cleanup` to run
it on demand without building an image. All cleanup runs default to dry run.
After validating deletion against a disposable GHCR package, maintainers can set
the repository Actions variable `DELETE_EXPIRED_PRERELEASES=true`. The workflow
needs admin access to the GHCR package for deletion. Do not remove the
`prerelease-ledger` tag: it records reservations so cleanup can't recycle a
numbered tag.

### Maintainer setup

GitHub Actions must be allowed to create release pull requests. The workflow uses `RELEASE_PLEASE_TOKEN` when supplied, otherwise `GITHUB_TOKEN`; provision appropriate repository/workflow permissions for a dedicated token if needed. Keep tokens in repository secrets, never tracked files.

For a new fork or release stream, align the release manifest, `mix.exs` version, and any baseline tag before enabling releases. The old `v0.1.0` bootstrap instruction is not an instruction to retag this existing repository. Tag creation and publishing are maintainer actions, not application installation steps.
