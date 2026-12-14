#!/usr/bin/env bash
# Sync every fork in forks.tsv with its upstream, wait for the release build and move the registry pin; also ship
# our own commits to a fork when upstream has not moved, and move the pins of engines we do not build.
# Env: GH_TOKEN (SYNC_TOKEN: forks + this repo), DRY_RUN=1 (push nothing, disable nothing, open no issues).
# Problems with one fork become an "Engine sync: ..." issue; only failures of the sync itself exit non-zero.
set -uo pipefail

OWNER=SingleBanana2632
SELF="$OWNER/omnicapsule-engines"
RELEASE_WORKFLOW=omnicapsule-release.yml
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$ROOT/engines_registry.json"
DRY_RUN="${DRY_RUN:-0}"
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$SELF}/actions/runs/${GITHUB_RUN_ID:-local}"
WAIT_MINUTES="${WAIT_MINUTES:-150}"
FAILED=0

log() { echo "[$ROW] $*"; }
summary() { log "$*"; [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "- **$ROW**: $*" >> "$GITHUB_STEP_SUMMARY"; return 0; }
fail() { summary "ERROR: $*"; echo "::error::[$ROW] $*"; return 1; }
dry() { [ "$DRY_RUN" = 1 ]; }

# One issue per title: comment on an open one (or one closed as not planned) instead of opening another.
issue() { # title body
    local title="Engine sync: $1" body="$2"$'\n\n'"Run: $RUN_URL" n
    if dry; then log "would open or comment on issue '$title': $2"; return 0; fi
    n=$(gh issue list -R "$SELF" --state all --limit 500 --json number,title,state,stateReason |
        jq -r --arg t "$title" '[.[] | select(.title == $t and (.state == "OPEN" or .stateReason == "NOT_PLANNED"))][0].number // empty') ||
        { fail "cannot list issues"; return 1; }
    if [ -n "$n" ]; then
        gh issue comment "$n" -R "$SELF" --body "$body" >/dev/null || fail "cannot comment on issue $n"
    else
        gh issue create -R "$SELF" --title "$title" --body "$body" >/dev/null || fail "cannot open issue '$title'"
    fi
}

listed() { # file comma-list
    case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}

# Disable every active workflow of the fork that keep_workflows does not list.
guard() { # fork keep
    local fork="$1" keep="$2" path file rows
    rows=$(gh api "repos/$OWNER/$fork/actions/workflows?per_page=100" -q '.workflows[] | select(.state == "active") | .path') ||
        { fail "cannot list workflows"; return 1; }
    while IFS= read -r path; do
        case "$path" in .github/workflows/*) ;; *) continue ;; esac
        file="${path##*/}"
        listed "$file" "$keep" && continue
        if dry; then log "would disable workflow $file"; else
            gh workflow disable "$file" -R "$OWNER/$fork" || { fail "cannot disable $file"; continue; }
        fi
        issue "$fork upstream workflow $file disabled" \
            "\`$file\` was active in $OWNER/$fork and is not in keep_workflows, so it was disabled. Review it; add it to keep_workflows in forks.tsv to allow it."
    done <<< "$rows"
}

# Newest release-workflow run matching the jq filter.
find_run() { # repo jq-filter
    gh run list -R "$1" --workflow "$RELEASE_WORKFLOW" --branch omnicapsule --limit 20 \
        --json databaseId,headSha,status,conclusion,url,event | jq -c "[.[] | select($2)][0] // empty"
}

wait_build() { # repo jq-filter fork
    local repo="$1" filter="$2" fork="$3" run="" status i
    for ((i = 0; i < WAIT_MINUTES; i++)); do
        sleep 60
        run=$(find_run "$repo" "$filter") || continue
        [ -n "$run" ] || continue
        status=$(jq -r .status <<< "$run")
        [ "$status" = completed ] || continue
        [ "$(jq -r .conclusion <<< "$run")" = success ] && return 0
        break
    done
    issue "$fork build failed" "The release build in $repo did not succeed: $(jq -r '.url // "no run found"' <<< "${run:-null}")"
    summary "build failed"
    return 1
}

# Newest release of a repo that is not a draft or prerelease, passes tag_filter and ships an asset for every glob:
# the release the app itself would pick (resolver.rs newest_with_asset, registry.rs matches_binary_glob).
# Newest by publish date: GitHub's list order is not by date (it put build-cd719d6ed before build-64c58c9ef).
newest_release() { # repo tag_filter globs-json
    gh api "repos/$1/releases?per_page=100" | jq -r --arg filter "$2" --argjson globs "$3" '
        def rx: ascii_downcase | split("|")
            | map(gsub("(?<c>[.+^$(){}\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*") | gsub("\\?"; "."))
            | "^(" + join("|") + ")$";
        def tag_ok: if $filter == "" then true elif $filter == "semver" then test("^v?[0-9]+(\\.[0-9]+)+$")
            else ascii_downcase | test($filter | rx) end;
        [sort_by(.published_at // "") | reverse | .[] | select((.draft or .prerelease) | not) | select(.tag_name | tag_ok) | . as $r
             | select($globs | all(. as $g | $r.assets | map(.name | ascii_downcase | test($g | rx)) | any))
        ][0].tag_name // empty'
}

# Move one release source's pin to its newest qualifying release.
pin() { # engine_id repo
    local id="$1" repo="$2" src tag old tmp
    src=$(jq -c --arg id "$id" --arg repo "$repo" \
        '[.engines[] | select(.id == $id) | .sources[] | select(.kind == "upstream_release" and .repo == $repo)][0] // empty' "$REGISTRY")
    [ -n "$src" ] || { fail "registry has no release source $repo for $id"; return 1; }
    tag=$(newest_release "$repo" "$(jq -r '.tag_filter // ""' <<< "$src")" "$(jq -c '[.assets[]] | unique' <<< "$src")") ||
        { fail "cannot list releases of $repo"; return 1; }
    [ -n "$tag" ] || { summary "no release of $repo ships every asset; pin unchanged"; return 0; }
    # "tag version": the version the app's update check reads follows the tag only for the first (preferred) release source.
    old=$(jq -r --arg id "$id" --arg repo "$repo" \
        '.engines[] | select(.id == $id) | ([.sources[] | select(.kind == "upstream_release")][0].repo == $repo) as $first
         | .pinned_version as $version | .sources[] | select(.kind == "upstream_release" and .repo == $repo)
         | "\(.pinned_tag) \(if $first then $version else .pinned_tag end)"' "$REGISTRY")
    if [ "$old" = "$tag $tag" ]; then summary "pin already $tag"; return 0; fi
    if dry; then summary "would pin $id ($repo) → $tag"; return 0; fi
    tmp=$(mktemp)
    jq --arg id "$id" --arg repo "$repo" --arg tag "$tag" --arg today "$(date -u +%F)" \
        '.updated_at = $today | (.engines[] | select(.id == $id)) |=
            ((if [.sources[] | select(.kind == "upstream_release")][0].repo == $repo then .pinned_version = $tag else . end)
             | (.sources[] | select(.kind == "upstream_release" and .repo == $repo) | .pinned_tag) = $tag)' \
        "$REGISTRY" > "$tmp" || { fail "jq failed"; return 1; }
    cp "$tmp" "$REGISTRY"
    git -C "$ROOT" -c user.name=omnicapsule-sync -c user.email=sync@omnicapsule.invalid \
        commit -q -m "sync: $id → $tag" -- engines_registry.json || { fail "cannot commit the pin"; return 1; }
    git -C "$ROOT" pull -q --rebase origin main && git -C "$ROOT" push -q origin HEAD:main || { fail "cannot push the pin"; return 1; }
    summary "pinned $id ($repo) → $tag"
}

# Start the release build in another repo (the 3DS bundle in omnicapsule-zakuro) and wait for it.
build_elsewhere() { # fork builder
    local last
    last=$(find_run "$OWNER/$2" true | jq -r '.databaseId // 0')
    gh workflow run "$RELEASE_WORKFLOW" -R "$OWNER/$2" --ref omnicapsule || { fail "cannot start the build in $2"; return 1; }
    wait_build "$OWNER/$2" ".event == \"workflow_dispatch\" and .databaseId > ${last:-0}" "$1"
}

# Upstream has not moved, but our own commits on omnicapsule may have: get them into the registry.
# Self-building forks already built them on push, so only the pin moves. A fork built elsewhere is in the pinned
# tag as its last 7-character sha (build-<zakuro sha7>-<3dsrecomp sha7>); a different head means a new build.
ship_own() { # fork engine builds (cwd: the fork's omnicapsule clone)
    local fork="$1" engine="$2" builds="$3" repo pinned head
    if [ "$builds" = self ]; then pin "$engine" "$OWNER/$fork"; return; fi
    repo="$OWNER/$builds"
    pin "$engine" "$repo" || return 1
    pinned=$(jq -r --arg id "$engine" --arg repo "$repo" \
        '[.engines[] | select(.id == $id) | .sources[] | select(.kind == "upstream_release" and .repo == $repo)][0].pinned_tag // ""' "$REGISTRY")
    head=$(git rev-parse HEAD)
    pinned="${pinned##*-}"
    [ "$pinned" = "${head::7}" ] && return 0
    if git cat-file -e "$pinned^{commit}" 2>/dev/null &&
        [ -z "$(git diff --name-only "$pinned" "$head" | grep -vE '(\.md$|^docs/)')" ]; then
        summary "only docs changed since $pinned, no build"; return 0
    fi
    if dry; then summary "would build $builds for ${head::7} and pin it"; return 0; fi
    build_elsewhere "$fork" "$builds" || return 0
    pin "$engine" "$repo"
}

sync_row() { # fork upstream branch engine builds keep drop
    local fork="$1" upstream="$2" branch="$3" engine="$4" builds="$5" keep="$6" drop="$7"
    local dir up main before head changed f new_workflows="" builder last
    dir=$(mktemp -d)
    git clone -q --branch omnicapsule "https://github.com/$OWNER/$fork" "$dir" || { fail "clone failed"; return 1; }
    cd "$dir" || return 1
    git config user.name omnicapsule-sync
    git config user.email sync@omnicapsule.invalid
    git fetch -q "https://github.com/$upstream" "$branch" || { fail "cannot fetch $upstream"; return 1; }
    up=$(git rev-parse FETCH_HEAD)
    main=$(git rev-parse origin/main)

    if [ "$up" = "$main" ] && git merge-base --is-ancestor "$main" HEAD; then
        summary "up to date (${up::7})"
        guard "$fork" "$keep"
        ship_own "$fork" "$engine" "$builds"
        return
    fi

    # Mirror: fork main only ever fast-forwards.
    if [ "$up" != "$main" ]; then
        if ! git merge-base --is-ancestor "$main" "$up"; then
            issue "$fork upstream rewrote history" "$upstream $branch (${up::7}) does not descend from $OWNER/$fork main (${main::7})."
            summary "upstream rewrote history"
            guard "$fork" "$keep"
            return
        fi
        if dry; then log "would fast-forward main ${main::7} → ${up::7}"; else
            git push -q origin "$up:refs/heads/main" || { fail "cannot push main"; guard "$fork" "$keep"; return 1; }
        fi
    fi

    before=$(git rev-parse HEAD)
    if ! git merge -q --no-edit -m "Engine auto-sync with upstream" "$up"; then
        git merge --abort
        issue "$fork merge conflict" "Merging $upstream ${up::7} into omnicapsule conflicts. Resolve it by hand."
        summary "merge conflict"
        guard "$fork" "$keep"
        return
    fi
    head=$(git rev-parse HEAD)
    changed=$(git diff --name-only "$before" "$head")

    if grep -qE '(^|/)LICENSE[^/]*$' <<< "$changed"; then
        issue "$fork license changed" "Merging $upstream ${up::7} touches a LICENSE file. Review it, then merge by hand."
        summary "license changed, not pushed"
        guard "$fork" "$keep"
        return
    fi
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        f="${f##*/}"
        listed "$f" "$keep" || listed "$f" "$drop" && continue
        issue "$fork new upstream workflow $f" "The merge adds \`.github/workflows/$f\`. Review it, then list it in forks.tsv under keep_workflows or drop_workflows."
        new_workflows="$new_workflows $f"
    done <<< "$(git diff --name-only --diff-filter=AR "$before" "$head" -- .github/workflows)"
    if [ -n "$new_workflows" ]; then
        summary "new upstream workflow(s)$new_workflows, not pushed"
        guard "$fork" "$keep"
        return
    fi

    builder="$fork"
    [ "$builds" = self ] || builder="$builds"
    if dry; then
        summary "would push the merge of ${up::7} and build in $builder"
        guard "$fork" "$keep"
        return
    fi
    git push -q origin omnicapsule || { fail "cannot push omnicapsule"; guard "$fork" "$keep"; return 1; }
    guard "$fork" "$keep"

    if [ "$builds" = self ]; then
        # The release workflow ignores docs-only pushes, so there is nothing to wait for.
        if [ -z "$(grep -vE '(\.md$|^docs/)' <<< "$changed")" ]; then summary "merged ${up::7} (docs only, no build)"; return; fi
        wait_build "$OWNER/$builder" ".headSha == \"$head\"" "$fork" || return 0
    else
        build_elsewhere "$fork" "$builder" || return 0
    fi
    pin "$engine" "$OWNER/$builder"
}

while IFS=$'\t' read -r -u 3 fork upstream branch engine builds keep drop; do
    [ -n "$fork" ] || continue
    ROW="$fork"
    (sync_row "$fork" "$upstream" "$branch" "$engine" "$builds" "$keep" "${drop:--}") || FAILED=1
done 3< <(tail -n +2 "$ROOT/forks.tsv" | tr -d '\r')

# Engines we do not build (eidos, the Switch recomps, their mirror-* copies here): pin each release source to the
# newest release the app would pick. The app's update check already offers that release to installed users.
ours=$(tail -n +2 "$ROOT/forks.tsv" | tr -d '\r' | awk -F'\t' -v o="$OWNER/" 'NF { print o $1; if ($5 != "self") print o $5 }')
pin_others() { # mirrors: 1 = only this repo's mirror-* sources, 0 = every other non-fork source
    local id repo
    while IFS=$'\t' read -r -u 3 id repo; do
        [ -n "$id" ] || continue
        grep -qxF "$repo" <<< "$ours" && continue
        if [ "$1" = 1 ]; then [ "$repo" = "$SELF" ] || continue; else [ "$repo" != "$SELF" ] || continue; fi
        ROW="$id ($repo)"
        pin "$id" "$repo" || FAILED=1
    done 3< <(jq -r '.engines[] | .id as $id | .sources[] | select(.kind == "upstream_release") | [$id, .repo] | @tsv' "$REGISTRY" | tr -d '\r')
}
pin_others 0
# Pushes made with the workflow's own token start no workflows, so mirror.yml would not see these pins until its
# weekly run: mirror the new upstream pins here, then pin the mirror-* sources to them in the same run.
ROW=mirror
bash "$ROOT/scripts/mirror.sh" || FAILED=1
pin_others 1

exit "$FAILED"
