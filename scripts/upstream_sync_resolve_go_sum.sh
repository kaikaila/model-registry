#!/usr/bin/env bash
# Merge an upstream commit into the current branch, resolving the merge only
# when every conflicted file is a go.sum.
#
# Usage: scripts/upstream_sync_resolve_go_sum.sh <upstream-commit>
#
# Run from a clean checkout of ODH main. A go.sum conflict is resolved by
# regenerating the file with `go mod tidy` against its auto-merged go.mod, then
# checked with `go mod verify` and `go build ./...`. On success, HEAD is the
# resulting merge commit.
#
# Writes `status` (resolved | unsupported | failed) and `detail` to
# $GITHUB_OUTPUT when set. Exits 0 for every outcome so the caller can report
# it; exits non-zero only for invalid input or a dirty working tree.
set -euo pipefail

upstream_commit=${1:?usage: $0 <upstream-commit>}
output=${GITHUB_OUTPUT:-/dev/null}

report() {
  local status=$1 detail=$2
  echo "status=${status}" >>"${output}"
  {
    echo "detail<<__DETAIL__"
    echo "${detail}"
    echo "__DETAIL__"
  } >>"${output}"
  echo "${status}: ${detail}"
}

if [[ -n "$(git status --porcelain)" ]]; then
  echo "The working tree must be clean." >&2
  exit 2
fi
git cat-file -e "${upstream_commit}^{commit}"
upstream_short=$(git rev-parse --short "${upstream_commit}")

if git merge-base --is-ancestor "${upstream_commit}" HEAD; then
  report unsupported "HEAD already contains ${upstream_short}; there is nothing to merge."
  exit 0
fi

if git merge --no-ff --no-commit "${upstream_commit}"; then
  # GitHub reported conflicts that a local merge does not reproduce. Leave the
  # decision to a human rather than guessing which result is right.
  git merge --abort
  report unsupported "A local merge of ${upstream_short} has no conflicts, so GitHub's mergeability result may be stale."
  exit 0
fi

conflicted=$(git diff --name-only --diff-filter=U)
if [[ -z "${conflicted}" ]]; then
  git merge --abort || true
  report failed "Merging ${upstream_short} failed without reporting conflicted files."
  exit 0
fi

unsupported=$(grep -Ev '(^|/)go\.sum$' <<<"${conflicted}" || true)
if [[ -n "${unsupported}" ]]; then
  git merge --abort
  report unsupported "Conflicts outside go.sum: $(paste -sd ' ' - <<<"${unsupported}")"
  exit 0
fi

while IFS= read -r go_sum; do
  module_dir=$(dirname "${go_sum}")
  echo "::group::Regenerate ${go_sum}"
  # Either side works as a starting point; go mod tidy rewrites the file from
  # the merged go.mod.
  git checkout --theirs -- "${go_sum}"
  if ! (cd "${module_dir}" && go mod tidy && go mod verify && go build ./...); then
    echo "::endgroup::"
    git merge --abort
    report failed "Could not regenerate ${go_sum}: go mod tidy, go mod verify, or go build failed in ${module_dir}."
    exit 0
  fi
  git add -- "${module_dir}/go.mod" "${module_dir}/go.sum"
  echo "::endgroup::"
done <<<"${conflicted}"

git commit --quiet --signoff --file=- <<EOF
chore: sync upstream kubeflow/hub main into ODH main

Merge kubeflow/hub@${upstream_short} into ODH main. The only conflicts were in
go.sum; each was regenerated with \`go mod tidy\` against its auto-merged go.mod:

$(sed 's/^/- /' <<<"${conflicted}")
EOF

report resolved "$(paste -sd ' ' - <<<"${conflicted}")"
