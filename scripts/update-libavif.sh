#!/usr/bin/env bash
#
# Watch AOMediaCodec/libavif and the pinned codec dependencies for new
# commits and update the pin file.
#
# - Resolves the newest commit for libavif (UPSTREAM_REF, default: the ref in
#   pin.json, or main) and for libaom and SVT-AV1-Tritium (default: main).
# - Compares each commit against pin.json and rewrites the pin when anything
#   changed.
# - Emits changed=true only when a pinned commit itself is new, so the caller
#   can trigger a rebuild exactly once per upstream commit.
#
# Environment:
#   UPSTREAM_REPO  libavif repository                (default AOMediaCodec/libavif)
#   UPSTREAM_REF   libavif branch/tag/commit         (default: pin ref, else main)
#   AOM_REPO       libaom repository URL             (default: pin repo, else googlesource)
#   AOM_REF        libaom branch/tag/commit          (default: pin ref, else main)
#   SVT_REPO       SVT-AV1-Tritium repository URL    (default: pin repo, else GitHub)
#   SVT_REF        SVT-AV1-Tritium branch/tag/commit (default: pin ref, else main)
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

pin_get() {
    if [[ -f "$PIN_FILE" ]]; then
        jq -r "$1 // empty" "$PIN_FILE" 2>/dev/null || true
    fi
}

resolve_git_sha() {
    local url="$1" ref="$2" sha=""
    if [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
        printf '%s\n' "$ref"
        return 0
    fi
    sha="$(git ls-remote "$url" "refs/heads/$ref" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    if [[ -z "$sha" ]]; then
        sha="$(git ls-remote "$url" "refs/tags/$ref^{}" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    fi
    if [[ -z "$sha" ]]; then
        sha="$(git ls-remote "$url" "refs/tags/$ref" 2>/dev/null | awk 'NR == 1 { print $1 }')"
    fi
    [[ -n "$sha" ]] || return 1
    printf '%s\n' "$sha"
}

DEP_KEYS=(aom svt)
DEP_LABELS=(libaom SVT-AV1-Tritium)
DEP_REPOS=(https://aomedia.googlesource.com/aom https://github.com/Uranite/svt-av1-tritium.git)
DEP_REFS=(main main)
DEP_REPO_ENVS=(AOM_REPO SVT_REPO)
DEP_REF_ENVS=(AOM_REF SVT_REF)

PIN_REPO="$(pin_get '.repo')"
PIN_REF="$(pin_get '.ref')"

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

CANDIDATE="$(jq -n \
    --arg repo "$UPSTREAM_REPO" \
    --arg ref "$UPSTREAM_REF" \
    --arg sha "$COMMIT" \
    --arg date "$COMMIT_DATE" \
    '{repo: $repo, ref: $ref, sha: $sha, date: $date, deps: {}}')"

CHANGED=false
PIN_SHA="$(pin_get '.sha')"
if [[ -n "$PIN_SHA" && "$PIN_SHA" == "$COMMIT" ]]; then
    log "Pinned libavif commit already matches upstream"
else
    CHANGED=true
    log "New libavif commit: ${PIN_SHA:-<none>} -> ${COMMIT}"
fi

declare -A DEP_SHAS=()
for i in "${!DEP_KEYS[@]}"; do
    key="${DEP_KEYS[$i]}"
    label="${DEP_LABELS[$i]}"
    repo_env="${DEP_REPO_ENVS[$i]}"
    ref_env="${DEP_REF_ENVS[$i]}"

    old_repo="$(pin_get ".deps.$key.repo")"
    old_ref="$(pin_get ".deps.$key.ref")"
    old_sha="$(pin_get ".deps.$key.sha")"
    repo="${!repo_env:-${old_repo:-${DEP_REPOS[$i]}}}"
    ref="${!ref_env:-${old_ref:-${DEP_REFS[$i]}}}"

    sha="$(resolve_git_sha "$repo" "$ref")" || die "could not resolve ${repo}@${ref}"
    DEP_SHAS[$key]="$sha"

    if [[ -n "$old_sha" && "$old_sha" == "$sha" ]]; then
        log "Pinned ${label} commit already matches upstream"
    else
        CHANGED=true
        log "New ${label} commit: ${old_sha:-<none>} -> ${sha}"
    fi

    dep="$(jq -n \
        --arg repo "$repo" \
        --arg ref "$ref" \
        --arg sha "$sha" \
        '{repo: $repo, ref: $ref, sha: $sha}')"
    CANDIDATE="$(jq --arg key "$key" --argjson dep "$dep" '.deps[$key] = $dep' <<< "$CANDIDATE")"
done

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
        for key in "${DEP_KEYS[@]}"; do
            dep_sha="${DEP_SHAS[$key]}"
            echo "${key}_commit=${dep_sha}"
            echo "${key}_version=${dep_sha:0:12}"
        done
    } >>"$GITHUB_OUTPUT"
fi

log "Done: ${UPSTREAM_REPO}@${SHORT_COMMIT} (changed=${CHANGED})"
