#!/usr/bin/env bash
#
# Watch AOMediaCodec/libavif for new commits and update the pin file.
#
# - Resolves the newest commit on UPSTREAM_REF (default: the ref in
#   pin.json, or main).
# - Compares the commit against pin.json and rewrites the pin when
#   anything changed.
# - Emits changed=true only when the pinned commit itself is new, so the caller
#   can trigger a rebuild exactly once per upstream commit.
#
# Environment:
#   UPSTREAM_REPO  upstream repository         (default AOMediaCodec/libavif)
#   UPSTREAM_REF   branch/tag/commit to follow (default: pin ref, else main)
#   DRY_RUN        1 to skip writing the pin file

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIN_FILE="$ROOT_DIR/pin.json"

log() {
    printf '%s\n' "$*" >&2
}

die() {
    log "error: $*"
    exit 1
}

need() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

need gh
need jq
need git

PIN_REPO=""
PIN_REF=""
PIN_SHA=""
if [[ -f "$PIN_FILE" ]]; then
    PIN_REPO="$(jq -r '.repo // empty' "$PIN_FILE")"
    PIN_REF="$(jq -r '.ref // empty' "$PIN_FILE")"
    PIN_SHA="$(jq -r '.sha // empty' "$PIN_FILE")"
fi

UPSTREAM_REPO="${UPSTREAM_REPO:-${PIN_REPO:-AOMediaCodec/libavif}}"
UPSTREAM_REF="${UPSTREAM_REF:-${PIN_REF:-main}}"
DRY_RUN="${DRY_RUN:-0}"

read -r COMMIT COMMIT_DATE < <(
    gh api "repos/${UPSTREAM_REPO}/commits/${UPSTREAM_REF}" \
        --jq '[.sha, .commit.committer.date] | @tsv'
)
[[ -n "$COMMIT" ]] || die "could not resolve ${UPSTREAM_REPO}@${UPSTREAM_REF}"

SHORT_COMMIT="${COMMIT:0:12}"

log "Upstream : ${UPSTREAM_REPO}@${UPSTREAM_REF}"
log "Commit   : ${COMMIT} (${COMMIT_DATE})"

CHANGED=true
if [[ -n "$PIN_SHA" && "$PIN_SHA" == "$COMMIT" ]]; then
    CHANGED=false
    log "Pinned commit already matches upstream"
else
    log "New upstream commit: ${PIN_SHA:-<none>} -> ${COMMIT}"
fi

CANDIDATE="$(jq -n \
    --arg repo "$UPSTREAM_REPO" \
    --arg ref "$UPSTREAM_REF" \
    --arg sha "$COMMIT" \
    --arg date "$COMMIT_DATE" \
    '{repo: $repo, ref: $ref, sha: $sha, date: $date}')"

PIN_CHANGED=true
if [[ -f "$PIN_FILE" ]] && printf '%s\n' "$CANDIDATE" | cmp -s - "$PIN_FILE"; then
    PIN_CHANGED=false
    log "Pin file is already up to date"
fi

if [[ "$PIN_CHANGED" == "true" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY_RUN: not writing ${PIN_FILE#"$ROOT_DIR"/}"
        printf '%s\n' "$CANDIDATE" | sed 's/^/    /' >&2
    else
        printf '%s\n' "$CANDIDATE" >"$PIN_FILE"
        log "Updated ${PIN_FILE#"$ROOT_DIR"/}"
    fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        echo "changed=${CHANGED}"
        echo "pin_changed=${PIN_CHANGED}"
        echo "repo=${UPSTREAM_REPO}"
        echo "ref=${UPSTREAM_REF}"
        echo "version=${SHORT_COMMIT}"
        echo "commit=${COMMIT}"
    } >>"$GITHUB_OUTPUT"
fi

log "Done: ${UPSTREAM_REPO}@${SHORT_COMMIT} (changed=${CHANGED})"
