#!/usr/bin/env bash
# Fail fast unless some branch head on GitHub is exactly the commit a release
# is about to target.
#
# GitHub refuses github.token (HTTP 403 "Resource not accessible by
# integration") a release whose target commit carries a workflow file that no
# branch head carries: creating that tag would need the `workflow` scope. A
# release candidate is cut from main and main moves on, so by promotion time
# main's head can carry newer workflow files. scripts/ops/cli-release.sh keeps
# release/cli-v<ver> at the release commit (step release_branch) from before
# promotion until the next release's rollout verification, so promotion,
# rollout verification and discovery renewal all find one; this check names
# that step instead of a late 403 after the slow steps.
#
# usage: scripts/require-release-target-branch-head.sh REPOSITORY COMMIT TAG
#   needs GH_TOKEN (contents: read is enough); read-only.

set -euo pipefail

die() { printf '::error::%s\n' "$*" >&2; exit 1; }

[ "$#" -eq 3 ] || die "usage: $0 REPOSITORY COMMIT TAG"
repo="$1" commit="$2" tag="$3"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "invalid repository: $repo"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "invalid commit: $commit"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid tag: $tag"

branches="$(gh api -H 'X-GitHub-Api-Version: 2026-03-10' \
  "repos/$repo/commits/$commit/branches-where-head" --jq '.[].name')" ||
  die "cannot list the branches whose head is $commit"
if [ -z "$branches" ]; then
  die "no branch head is at the release commit $commit, so GitHub would refuse this workflow's token (HTTP 403) when it creates the release. Push release/cli-$tag at it first: scripts/ops/cli-release.sh _release-branch ${tag#v} $commit (step release_branch of scripts/ops/cli-release.sh next)."
fi
printf 'release commit %s is the head of: %s\n' "$commit" "$(printf '%s' "$branches" | tr '\n' ' ' | sed 's/ $//')"
