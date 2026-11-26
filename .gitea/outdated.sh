#!/bin/sh
# Keeps one open "Outdated packages" issue listing every package in srcpkgs/
# that is behind upstream, so a package whose update bot is green but stuck
# (Bitwarden and Element in Nov 2026), or that has no bot, still shows up.
#
# Uses `xbps-src update-check`. A package it cannot check by itself gets a
# file in .gitea/update-check/<pkg>, in the format of a void-packages `update`
# file: site=, pattern=, ignore=, or disabled="reason" to leave it out.
#
# Usage: outdated.sh <void-packages checkout>, from this repo's root, on Void.
# With API and TOKEN set it updates the issue; without, it prints the list.
set -eu

VP=$1
TITLE="Outdated packages"

for d in srcpkgs/*; do
    [ -L "$d" ] && continue
    pkg=${d##*/}
    rm -rf "$VP/srcpkgs/$pkg"
    cp -r "$d" "$VP/srcpkgs/$pkg"
    [ ! -f ".gitea/update-check/$pkg" ] || cp ".gitea/update-check/$pkg" "$VP/srcpkgs/$pkg/update"
done

# Prints "behind<TAB>line" or "unchecked<TAB>line" for a package, or nothing.
check() {
    name=$(sed -n 's/^pkgname=//p' "srcpkgs/$1/template" | head -n1)
    cur=$(sed -n 's/^version=//p' "srcpkgs/$1/template" | head -n1)
    out=$(cd "$VP" && XBPS_UPDATE_CHECK_VERBOSE=1 ./xbps-src update-check "$1" 2>&1) || true
    case "$out" in
        *"update-check DISABLED"*) return 0 ;;
        # xbps-src itself failed (it refuses to run as root, for one); stop
        # instead of reporting every package as unchecked
        *ERROR:*) printf '%s\n' "$out" >&2; exit 1 ;;
    esac
    new=$(printf '%s\n' "$out" | sed -n "s/^${name}-${cur} -> ${name}-//p" | tail -n1)
    if [ -n "$new" ]; then
        printf 'behind\t- `%s` %s -> %s\n' "$1" "$cur" "$new"
    # A lookup that does not even see the packaged version is reading the
    # wrong page, so its silence means nothing.
    elif ! printf '%s\n' "$out" | grep -Fqx "found version $cur"; then
        printf 'unchecked\t- `%s` %s\n' "$1" "$cur"
    fi
}

results=$(mktemp)
for d in srcpkgs/*; do
    [ -L "$d" ] && continue
    pkg=${d##*/}
    r=$(check "$pkg")
    # one retry: update-check gives each fetch 10 seconds
    case "$r" in unchecked*) r=$(check "$pkg") ;; esac
    [ -z "$r" ] || printf '%s\n' "$r" >> "$results"
done

# Built against Void's Qt, so it has to move when Void's qt6-base does.
qt=$(sed -n 's/^version=//p' "$VP/srcpkgs/qt6-base/template" | head -n1)
ours=$(sed -n 's/^version=//p' srcpkgs/qt6-position-void/template | head -n1)
[ "$qt" = "$ours" ] || printf 'behind\t- `qt6-position-void` %s -> %s (Void qt6-base)\n' "$ours" "$qt" >> "$results"

body=$(
    if grep -q '^behind' "$results"; then
        echo "Behind upstream:"
        sed -n 's/^behind\t//p' "$results"
    fi
    if grep -q '^unchecked' "$results"; then
        echo
        echo "Could not check (add or fix \`.gitea/update-check/<pkg>\`):"
        sed -n 's/^unchecked\t//p' "$results"
    fi
)
printf '%s\n' "$body"
[ -n "${TOKEN:-}" ] || exit 0

api() { curl -sf -H "Authorization: token ${TOKEN}" -H 'Content-Type: application/json' "$@"; }
issue=$(api "${API}/issues?state=open&type=issues&limit=50" | jq -c --arg t "$TITLE" '[.[] | select(.title == $t)][0] // empty')
num=$(printf '%s' "$issue" | jq -r '.number // empty')

if [ -z "$body" ]; then
    [ -z "$num" ] || {
        api -X POST "${API}/issues/${num}/comments" -d '{"body":"Everything is current."}' >/dev/null
        api -X PATCH "${API}/issues/${num}" -d '{"state":"closed"}' >/dev/null
    }
elif [ -z "$num" ]; then
    api -X POST "${API}/issues" -d "$(jq -n --arg t "$TITLE" --arg b "$body" '{title:$t,body:$b}')" >/dev/null
elif [ "$(printf '%s' "$issue" | jq -r .body)" != "$body" ]; then
    api -X PATCH "${API}/issues/${num}" -d "$(jq -n --arg b "$body" '{body:$b}')" >/dev/null
fi
