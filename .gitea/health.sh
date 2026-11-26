#!/bin/sh
# Keeps one open issue in this repo per broken workflow, across every package
# repo in packages.conf plus this one, and closes it once the workflow is
# green again. A workflow is broken when its last two finished runs failed
# (one red run is usually a GitHub rate limit) or when a scheduled one has not
# run for three days.
#
# Needs: API (this repo's API URL), SERVER, OWNER, TOKEN (issues here),
# READ_TOKEN (Actions runs of the other repos).
set -eu

EXTRA_REPOS="void-zenkernel void-repo"
PREFIX="CI failing: "

get() { curl -sf -H "Authorization: token $2" "$1"; }
post() { curl -sf -X "$1" -H "Authorization: token ${TOKEN}" -H 'Content-Type: application/json' "$2" -d "$3" >/dev/null; }

# Prints "repo/workflow<TAB>reason<TAB>run url" for each broken workflow in
# the runs JSON on stdin.
broken() {
    jq -r --arg repo "$1" --argjson now "$(date +%s)" '
        def ts: sub("\\.[0-9]+"; "") | strptime("%Y-%m-%dT%H:%M:%S%z") | mktime;
        [.[] | . + {wf: (.path | split("@")[0])}] | group_by(.wf)[]
        | sort_by(.created_at) | reverse
        | (map(select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure")))) as $done
        | if ($done | length) > 0 and ($done[0:2] | all(.conclusion == "failure")) then
              "\($repo)/\(.[0].wf)\tlast runs failed\t\($done[0].html_url)"
          elif any(.event == "schedule") and (.[0].created_at | ts) < $now - 259200 then
              "\($repo)/\(.[0].wf)\tscheduled, but has not run since \(.[0].created_at[0:10])\t\(.[0].html_url)"
          else empty end'
}

repos=$( { sed -e 's/#.*//' packages.conf | awk 'NF {print $NF}' | sed -e 's#.*/##' -e 's#\.git$##'; printf '%s\n' $EXTRA_REPOS; } | sort -u)

found=$(mktemp)
for repo in $repos; do
    runs=$( { get "${SERVER}/api/v1/repos/${OWNER}/${repo}/actions/runs?limit=50&page=1" "$READ_TOKEN" \
              && get "${SERVER}/api/v1/repos/${OWNER}/${repo}/actions/runs?limit=50&page=2" "$READ_TOKEN"; } \
            | jq -s '[.[].workflow_runs[]?]') || {
        printf '%s\tcould not read its Actions runs\t%s\n' "$repo" "https://git.deadzone.lol/${OWNER}/${repo}/actions" >> "$found"
        continue
    }
    printf '%s' "$runs" | broken "$repo" >> "$found"
done

issues=$(get "${API}/issues?state=open&type=issues&limit=50" "$TOKEN")

# build.yml files its own "Build failures (<arch>)" issues for package failures.
if printf '%s' "$issues" | jq -e 'any(.[]; .title | startswith("Build failures"))' >/dev/null; then
    grep -v '^void-repo/build.yml	' "$found" > "$found.tmp" || true
    mv "$found.tmp" "$found"
fi

while IFS='	' read -r name reason url; do
    title="${PREFIX}${name}"
    echo "::error::${name}: ${reason} (${url})"
    if ! printf '%s' "$issues" | jq -e --arg t "$title" 'any(.[]; .title == $t)' >/dev/null; then
        post POST "${API}/issues" "$(jq -n --arg t "$title" --arg b "${reason}: ${url}" '{title:$t,body:$b}')"
    fi
done < "$found"

printf '%s' "$issues" | jq -r --arg p "$PREFIX" '.[] | select(.title | startswith($p)) | "\(.number)\t\(.title | ltrimstr($p))"' |
while IFS='	' read -r num name; do
    cut -f1 "$found" | grep -Fqx "$name" && continue
    post POST "${API}/issues/${num}/comments" '{"body":"Green again."}'
    post PATCH "${API}/issues/${num}" '{"state":"closed"}'
done

[ ! -s "$found" ]
