# shared-workflows

Reusable GitHub Actions workflows for the repos in this org, so CI is defined once and every repo calls it in a few lines.

## Workflows

| Workflow | Does |
|---|---|
| [`python-checks.yml`](.github/workflows/python-checks.yml) | `uv sync --locked`, `ruff check`, `ruff format --check`, `pytest`, with uv at the version in the repo's `.tool-versions` |
| [`security-scan.yml`](.github/workflows/security-scan.yml) | checkov, trivy, gitleaks and actionlint, combined into one report and PR comment. Fails on any Checkov finding (skip deliberate ones inline), fixable HIGH/CRITICAL vulnerabilities, leaked secrets or workflow errors. Comments only when there are findings (`comment_when_clean: true` to always comment). `scans` picks which run (all four by default), e.g. `"trivy, gitleaks, actionlint"` in repos without infrastructure code |
| [`format-check.yml`](.github/workflows/format-check.yml) | `terraform fmt`, `terragrunt hcl format`, and `bash -n` and [ShellCheck](https://www.shellcheck.net) on every `.sh` file |
| [`kubernetes-check.yml`](.github/workflows/kubernetes-check.yml) | kubeconform on every manifest, rendered kustomization and rendered Helm chart under `manifests_dir` (default `gitops`; a chart renders once per values file in its `ci/` folder, else with its defaults), with custom resources checked against the CRDs-catalog at a pinned commit; `-strict`, so unknown fields fail. kubectl, kubeconform and helm come from the repo's `.tool-versions` |
| [`terragrunt-plan.yml`](.github/workflows/terragrunt-plan.yml) | read-only `terragrunt plan` of every stack under `terragrunt_working_dir`, via an OIDC role passed as the `aws_role_arn` secret. Safe for public repos: the PR comment and step summary list resource addresses and types only; the log shows only one-line error summaries with the account ID masked; plan files never leave the runner. With `fail_on_changes: true` (e.g. on a schedule) it fails when anything would change: a drift check. `before_plan` runs a script from the calling repo after AWS sign-in, with its `.tool-versions` tools installed (e.g. signing in to a chart registry). |
| [`terragrunt-apply.yml`](.github/workflows/terragrunt-apply.yml) | `terragrunt apply` of every stack under one environment's directory, in dependency order, from the tip of the default branch (with `infra_paths`, also a commit whose files under those paths match the tip's, so an approval isn't lost to unrelated merges), in a GitHub environment (`environment` input) whose OIDC role is passed as `aws_role_arn`. Each stack's saved plan is applied unless it would destroy or replace something; that stops the run for a local apply. `preview_terragrunt_working_dir` then plans another environment read-only (e.g. prod after dev), so its plan is in the summary before that environment is approved. Same public-repo safety as the plan |
| [`push-image.yml`](.github/workflows/push-image.yml) | gives the commit a multi-architecture (x86 and ARM) image in ECR, tagged with the commit: built from `<image>/Dockerfile` if anything under `paths` changed since the previous commit, otherwise the previous commit's image tagged again. Runs in a GitHub environment (`images` by default) whose `IMAGES_ROLE_ARN` and `REGISTRY` secrets the caller passes on under the same names; for several images, call it from a matrix |

The individual scanners (`scan-checkov.yml`, `scan-trivy.yml`, `scan-gitleaks.yml`, `scan-actionlint.yml`) and `sarif-report.yml` can also be called on their own.

## Using one

```yaml
# .github/workflows/python-checks.yml in a calling repo
name: python-checks
on:
  pull_request:
    branches: [main]
permissions:
  contents: read
jobs:
  python:
    uses: amcaughan-personal/shared-workflows/.github/workflows/python-checks.yml@<commit sha> # v1.2.3
```

Pin the **commit SHA** of a version tag, with the version in a comment: the caller runs
exactly the code it was tested with, and Dependabot reads the comment to propose newer
versions.

## Updating callers

Every merge to `main` is tagged automatically ([`tag.yml`](.github/workflows/tag.yml)):
the next patch version, or the next minor or major version if the PR has a
`release: minor` or `release: major` label. Use major for breaking changes, such as a removed
input. Tags can't be moved or deleted.

Calling repos' Dependabot sees new tags and opens a PR bumping their pins, grouped and
without the 7-day cooldown that applies to third-party updates.

## How it works

- Workflows that use this repo's composite actions (`.github/actions/`) check out this repo at `job.workflow_sha`, the commit the reusable workflow itself runs from. A plain `uses: ./.github/actions/...` would resolve against the *calling* repo's checkout and fail.
- `cancel-superseded` is called directly by a repo's workflow (`uses: amcaughan-personal/shared-workflows/.github/actions/cancel-superseded@<sha>`), as its first job, with `actions: write`. It force-cancels older runs of that workflow on the same branch that are waiting for approval or queued, and never one in progress. For apply workflows whose runs wait for approval: put the concurrency group on the apply job, not the whole workflow, so a new run can start and clear stale ones.
- `setup-terragrunt` installs Terraform and Terragrunt at the versions in the calling repo's `.tool-versions` for `format-check`, `terragrunt-plan` and `terragrunt-apply`. Terragrunt is checksum-verified, cached per version, and its download retried (GitHub release downloads fail now and then).
- Inputs reach shell scripts through `env:` rather than `${{ }}` interpolation.
