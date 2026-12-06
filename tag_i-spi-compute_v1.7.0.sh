#!/usr/bin/env bash
# =============================================================================
# tag_i-spi-compute_v1.7.1.sh -- tag i-spi-compute v1.7.0 AFTER
#   (1) curveRbayes PR #7 is merged AND tagged v0.8.0, and
#   (2) i-spi-compute PR #26 (branch group-scale-setting) is merged into main.
#
# The tag builds BOTH images (worker and api) from the tagged commit through the
# build-worker and build-api workflows (`v*` tags). The worker build pins
# CURVERBAYES_REF=v0.8.0, so it fails if that curveRbayes tag does not exist --
# this script refuses to tag until it does.
#
# Usage (Git Bash):
#   bash tag_i-spi-compute_v1.7.0.sh                 # asks before pushing
#   REPO=/c/path/to/i-spi-compute bash tag_i-spi-compute_v1.7.0.sh
#   NO_PUSH=1 bash tag_i-spi-compute_v1.7.0.sh       # tag locally only
#   YES=1 bash tag_i-spi-compute_v1.7.0.sh           # skip the confirmation
#
# Never force-pushes, never moves or deletes a tag.
# After the images are built: bump the image tags in dartmouth/k8s-madi
# (preprod-rcikube6/i-spi-compute*.k8s.yaml, api AND worker, all tiers incl.
# goat), run migration 016, then delete the worker pods.
# =============================================================================
set -euo pipefail
# Git Bash would otherwise rewrite "origin/main:path" arguments into Windows path lists.
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*"

VERSION="1.7.1"
TAG="v${VERSION}"
BAYES_TAG="v0.8.0"
BAYES_URL="https://github.com/immunoplex/curveRbayes.git"
REPO="${REPO:-/c/Users/d78039e/Documents/R-git/i-spi-compute}"

command -v git >/dev/null || { echo "ERROR: git not found."; exit 1; }
cd "$REPO" || { echo "ERROR: cannot cd to $REPO"; exit 1; }
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "ERROR: $REPO is not a git repository."; exit 1; }
git remote get-url origin | grep -qi "i-spi-compute" || { echo "ERROR: origin is not the i-spi-compute repository."; exit 1; }

# 1. The curveRbayes tag the image build pins must exist
if ! git ls-remote --exit-code --tags "$BAYES_URL" "$BAYES_TAG" >/dev/null 2>&1; then
  echo "ERROR: curveRbayes tag $BAYES_TAG not found at $BAYES_URL."
  echo "       Merge curveRbayes PR #7 and run tag_curveRbayes_v0.8.0.sh first."; exit 1
fi

# 2. Everything is checked and tagged on origin/main itself, so your working tree,
# current branch and local files do not matter.
git fetch origin --tags --quiet
REF="origin/main"
show() { git show "$REF:$1"; }

# 3. main must contain PR #26
git cat-file -e "$REF:worker/migrations/016_group_scale_rule_setting.sql" 2>/dev/null || { echo "ERROR: migration 016 missing on origin/main. Is PR #26 merged?"; exit 1; }
show worker/worker.Dockerfile | grep -q "^ARG CURVERBAYES_REF=${BAYES_TAG}" || { echo "ERROR: worker.Dockerfile does not pin CURVERBAYES_REF=${BAYES_TAG}."; exit 1; }
show .github/workflows/build-worker.yml | grep -q "CURVERBAYES_REF: ${BAYES_TAG}" || { echo "ERROR: build-worker.yml does not pin CURVERBAYES_REF: ${BAYES_TAG}."; exit 1; }
show worker/worker_curveR.R | grep -q "group_scale_rule" || { echo "ERROR: worker_curveR.R has no group_scale_rule."; exit 1; }
show api/app.py | grep -q "GROUP_SCALE_RULES" || { echo "ERROR: api/app.py has no GROUP_SCALE_RULES."; exit 1; }

# 4. Tag must be free
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then echo "ERROR: tag $TAG already exists locally."; exit 1; fi
if git ls-remote --exit-code --tags origin "$TAG" >/dev/null 2>&1; then echo "ERROR: tag $TAG already exists on origin."; exit 1; fi

COMMIT="$(git rev-parse --short "$REF")"
echo "Repo:      $REPO"
echo "Commit:    origin/main @ $COMMIT  ($(git log -1 --format=%s "$REF"))"
echo "Tag:       $TAG   (builds worker + api images)"
echo "Pins:      curveRbayes $BAYES_TAG (exists), curveRcore $(show worker/worker.Dockerfile | grep -o 'CURVERCORE_REF=v[0-9.]*' | head -1 | cut -d= -f2), curveRfreq $(show worker/worker.Dockerfile | grep -o 'CURVERFREQ_REF=v[0-9.]*' | head -1 | cut -d= -f2)"
echo

if [ "${YES:-0}" != "1" ] && [ "${NO_PUSH:-0}" != "1" ]; then
  read -r -p "Create annotated tag $TAG on $COMMIT and push it? [y/N] " ans
  [ "${ans:-N}" = "y" ] || { echo "Aborted; nothing changed."; exit 1; }
fi

git tag -a "$TAG" -m "i-spi-compute ${VERSION}: group_scale_rule setting (curveRbayes ${BAYES_TAG}), migration 016" "$REF"
echo "Tagged $TAG."
if [ "${NO_PUSH:-0}" = "1" ]; then echo "NO_PUSH=1: tag not pushed. Push with: git push origin $TAG"; exit 0; fi
git push origin "$TAG"

echo
echo "Pushed. Watch the builds: https://github.com/immunoplex/i-spi-compute/actions"
echo "When both images exist (ghcr.io/immunoplex/i-spi-compute-{api,worker}:${VERSION}):"
echo "  1. bump the image tags in k8s-madi (main, sim, llama, goat; api and worker)"
echo "  2. run worker/migrations/016_group_scale_rule_setting.sql"
echo "  3. delete the four worker pods so they pull ${VERSION}"
