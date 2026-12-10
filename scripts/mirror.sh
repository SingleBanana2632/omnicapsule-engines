#!/usr/bin/env bash
# Copy the pinned upstream release assets of every download-only engine, unmodified and with the upstream
# license, into release mirror-<engine id>-<tag> of this repo.
# Env: GH_TOKEN, DRY_RUN=1 (download and publish nothing).
set -uo pipefail

OWNER=SingleBanana2632
SELF="$OWNER/omnicapsule-engines"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DRY_RUN="${DRY_RUN:-0}"
# Upstreams without a license file that we mirror anyway, until their author objects.
ALLOW_UNLICENSED=" Hailey-Ross/gen4recomp "
FAILED=0

log() { echo "[$id] $*"; }
summary() { log "$*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "- **$id**: $*" >> "$GITHUB_STEP_SUMMARY"; return 0; }
fail() { summary "ERROR: $*"; echo "::error::[$id] $*"; return 1; }

mirror_engine() { # id repo tag globs(space separated)
    local repo="$2" pinned="$3" globs="$4" tag="mirror-$1-$3" licenses dir glob lic f
    local -a patterns
    if gh release view "$tag" -R "$SELF" >/dev/null 2>&1; then summary "$tag exists"; return 0; fi
    licenses=$(gh api "repos/$repo/contents?ref=$pinned" -q '.[] | select(.type == "file" and (.name | test("^(LICENSE|LICENCE|COPYING)"; "i"))) | .name') ||
        { fail "cannot list $repo at $pinned"; return 1; }
    if [ -z "$licenses" ] && [[ "$ALLOW_UNLICENSED" != *" $repo "* ]]; then
        summary "skipped: $repo has no license file at $pinned"; return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then summary "would create $tag from $repo $pinned ($globs; $(echo $licenses))"; return 0; fi

    dir=$(mktemp -d)
    read -r -a patterns <<< "$globs"
    for glob in "${patterns[@]}"; do
        gh release download "$pinned" -R "$repo" -p "$glob" -D "$dir" --skip-existing ||
            { fail "no asset matches $glob in $repo $pinned"; return 1; }
    done
    (cd "$dir" && for f in *; do sha256sum "$f" > "$f.sha256" || exit 1; done) || { fail "checksum failed"; return 1; }
    while IFS= read -r lic; do
        [ -n "$lic" ] || continue
        gh api -H "Accept: application/vnd.github.raw" "repos/$repo/contents/$lic?ref=$pinned" > "$dir/$lic" ||
            { fail "cannot download $lic"; return 1; }
    done <<< "$licenses"
    gh release create "$tag" "$dir"/* -R "$SELF" --latest=false --title "$tag" \
        --notes "Unmodified mirror for OmniCapsule of https://github.com/$repo release $pinned.${licenses:+ License included.}" ||
        { fail "cannot create $tag"; return 1; }
    rm -rf -- "$dir"
    summary "created $tag"
}

rows=$(jq -r --arg own "$OWNER/" '
    .engines[]
    | . as $e | (.sources[0] // empty) as $s
    | select(($s.kind == "upstream_release" or $s.kind == "upstream_installer") and $s.pinned_tag != null)
    | select($s.repo | startswith($own) | not)
    | [$e.id, $s.repo, $s.pinned_tag, ([$s.assets[]] | unique | join(" "))] | @tsv' "$ROOT/engines_registry.json") || exit 1

while IFS=$'\t' read -r -u 3 id repo pinned globs; do
    [ -n "$id" ] || continue
    mirror_engine "$id" "$repo" "$pinned" "$globs" || FAILED=1
done 3<<< "$(tr -d '\r' <<< "$rows")"

exit "$FAILED"
