#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Discover every consumable Jsonnet library in the jsonnet-libs org (plus the
# grafana/grafonnet special case) and emit libraries.json — the manifest the
# build workflow matrices over. Run in CI with GITHUB_TOKEN.
#
# A repo is a library when it ships consumable jsonnet: a root main.libsonnet
# (single-version), version subdirs each with main.libsonnet (multi-version),
# or any .libsonnet at all (e.g. docsonnet). Generators/docs/playgrounds have
# none and are skipped. Versions are NOT recorded — the build enumerates them at
# the pinned SHA. Each entry also carries its transitive dependency `closure`
# (other JOI library names it imports, read from jsonnetfile.json and from the
# imports of its entry files, all at the recorded SHA) so the joi chart can
# auto-enable a library's dependencies.
set -euo pipefail

# Retry transient failures — 5xx (including 504 gateway timeouts on the large
# recursive-tree endpoint), 429 rate limits, and connection blips. --retry-delay 0
# selects curl's exponential backoff and lets it honor a Retry-After header; the
# old fixed 2s delay ignored Retry-After and burned the whole budget in seconds.
# --retry-all-errors also retries non-standard error responses; --retry-max-time
# bounds the per-call retry window so a sustained outage can't hang the daily run.
# A genuinely-gone repo (persistent 404) still fails after the retries and is
# dropped as intended. On a final failure the wrappers name the exact URL and
# curl exit code, so a 504 says which request timed out.
RETRY=(--retry 6 --retry-all-errors --retry-delay 0 --retry-max-time 120)
api() {
  local url="https://api.github.com/$1" rc=0
  curl -fsSL "${RETRY[@]}" -H "Authorization: Bearer ${GITHUB_TOKEN}" -H "Accept: application/vnd.github+json" "$url" || rc=$?
  [ "$rc" -eq 0 ] || { echo "FETCH FAILED (curl $rc): $url" >&2; return "$rc"; }
}
raw() { # not API-rate-limited
  local url="https://raw.githubusercontent.com/$1" rc=0
  curl -fsSL "${RETRY[@]}" "$url" || rc=$?
  [ "$rc" -eq 0 ] || { echo "FETCH FAILED (curl $rc): $url" >&2; return "$rc"; }
}

classify() { # paths  ->  kind|skip
  local paths="$1" toplevel
  # Match against here-strings, never `echo "$paths" | grep -q`: under
  # `set -o pipefail` a `grep -q` that early-exits on its first match closes the
  # pipe while echo is still writing, so echo dies with SIGPIPE and the whole
  # pipeline reports failure even though grep DID match. For a large repo
  # (k8s-libsonnet ships thousands of paths) that misreads the match as "no
  # match", so the library is wrongly classified `skip` and never built. A
  # here-string has no upstream writer process to receive SIGPIPE.
  #
  # Top-level version dirs each holding main.libsonnet (X/main.libsonnet),
  # excluding _private/.dot/docs prefixes -> multi-version. Capture the matches
  # first (read fully, no early exit) so the prefix check runs on that small set
  # without another large pipe.
  toplevel="$(grep -E '^[^/]+/main\.libsonnet$' <<<"$paths" || true)"
  if [ -n "$toplevel" ] && grep -qvE '^(_|\.|docs/)' <<<"$toplevel"; then
    grep -qx 'main.libsonnet' <<<"$paths" || { echo multi; return; }
  fi
  grep -qx 'main.libsonnet' <<<"$paths" && { echo single; return; }
  grep -q '\.libsonnet$' <<<"$paths" && { echo single; return; }
  echo skip
}

# Direct dependency library names from a repo's jsonnetfile.json (root if present,
# else the newest version subdir's). Maps each dep's git remote to its repo name.
# A failed fetch returns non-zero: at a resolved SHA the file exists, so the
# failure is transient. A file that does not parse is a property of the commit
# and yields no dependencies.
jsonnetfile_deps() { # org repo sha paths
  local org="$1" repo="$2" sha="$3" paths="$4" jf body
  jf="$(echo "$paths" | grep -x 'jsonnetfile.json' || true)"
  [ -n "$jf" ] || jf="$(echo "$paths" | grep -E '/jsonnetfile\.json$' | sort -V | tail -1 || true)"
  [ -n "$jf" ] || { echo '[]'; return; }
  body="$(raw "${org}/${repo}/${sha}/${jf}")" || return
  jq -c '[.dependencies[]?.source.git.remote // empty
         | sub("\\.git$";"") | sub("^https?://github.com/";"") | split("/")[1]]
         | unique' <<<"$body" 2>/dev/null || {
    echo "jsonnetfile unparsable, no deps from it: ${org}/${repo}/${jf}@${sha}" >&2
    echo '[]'
  }
}

LEGACY_IMPORTS="$(dirname "${BASH_SOURCE[0]}")/legacy-imports.json"

# Library names a repo imports from its entry files: main.libsonnet and
# gen.libsonnet at the root, else in the newest version subdir. The generated
# jsonnet-libs libraries ship no jsonnetfile.json and import docsonnet by jb's
# legacy name (import 'doc-util/main.libsonnet'), so jsonnetfile_deps alone
# misses that dependency. A canonical import github.com/<org>/<repo>/... names
# <repo>; a legacy name listed in hack/legacy-imports.json names the repo of the
# path it stands for. Relative imports name nothing. A failed fetch returns
# non-zero.
import_deps() { # org repo sha paths
  local org="$1" repo="$2" sha="$3" paths="$4" dir="" f b body=""
  if ! grep -qx 'main.libsonnet' <<<"$paths"; then
    dir="$(grep -E '^[^/]+/main\.libsonnet$' <<<"$paths" | grep -vE '^(_|\.|docs/)' \
      | sort -V | tail -1 || true)"
    [ -n "$dir" ] || { echo '[]'; return; }
    dir="${dir%main.libsonnet}"
  fi
  for f in main.libsonnet gen.libsonnet; do
    grep -qxF "${dir}${f}" <<<"$paths" || continue
    b="$(raw "${org}/${repo}/${sha}/${dir}${f}")" || return
    body+="$b"$'\n'
  done
  printf '%s' "$body" \
    | { grep -oE "import(str|bin)?[[:space:]]*['\"][^'\"]+['\"]" || true; } \
    | sed -E "s/^import(str|bin)?[[:space:]]*['\"]//; s/['\"]\$//" \
    | jq -Rsc --slurpfile legacy "$LEGACY_IMPORTS" --arg self "$repo" '
        [split("\n")[] | select(. != "")
         | if startswith("github.com/") then split("/")[2]
           else ($legacy[0][split("/")[0]] // empty | split("/")[2]) end]
        | unique - [$self]'
}

# Command substitutions clear -e, so each half carries its status explicitly.
direct_deps() { # org repo sha paths
  local a b
  a="$(jsonnetfile_deps "$@")" || return
  b="$(import_deps "$@")" || return
  jq -nc --argjson a "$a" --argjson b "$b" '$a + $b | unique'
}

drop() { echo "DROP ($2): $1" >&2; } # name reason

# Discover one library: resolve its branch to a commit SHA, then read the tree,
# the kind and the dependencies at that SHA, so the entry describes one commit
# whatever upstream pushes meanwhile. Any failed read drops the library from
# this run's fresh set, and the superset merge below keeps its committed entry
# whole. A library that was never discovered appears on the first run whose
# reads all succeed; a persistent miss shows as a DROP line on every run.
add() { # name org repo branch [kind]
  local name="$1" org="$2" repo="$3" branch="$4" kind="${5:-}" sha tree truncated paths deps
  sha="$(api "repos/${org}/${repo}/commits/${branch}" | jq -r '.sha // empty')" \
    || { drop "$name" "commit fetch failed"; return 0; }
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { drop "$name" "no commit SHA for ${branch}"; return 0; }
  tree="$(api "repos/${org}/${repo}/git/trees/${sha}?recursive=1")" \
    || { drop "$name" "tree fetch failed"; return 0; }
  if ! { truncated="$(jq -r '.truncated' <<<"$tree")" && paths="$(jq -r '.tree[]?.path' <<<"$tree")"; }; then
    drop "$name" "unreadable tree"; return 0
  fi
  # GitHub caps a recursive tree at ~100k entries / 7 MB and sets truncated=true.
  # A version-dir main.libsonnet sorts after that library's whole _gen/** subtree,
  # so truncation hides exactly the path classify() keys on and would misclassify
  # a large multi-version library (k8s-libsonnet is the one at risk) as single.
  [ "$truncated" != true ] || { drop "$name" "truncated tree, cannot classify reliably"; return 0; }
  if [ -z "$kind" ]; then
    kind="$(classify "$paths")"
    [ "$kind" != skip ] || { echo "skip (no jsonnet): $name" >&2; return 0; }
  fi
  echo "discover + $name ($kind)" >&2
  deps="$(direct_deps "$org" "$repo" "$sha" "$paths")" \
    || { drop "$name" "dependency fetch failed"; return 0; }
  emit+=("$(jq -nc --arg name "$name" --arg org "$org" --arg repo "$repo" \
      --arg source "https://github.com/${org}/${repo}" --arg branch "$branch" \
      --arg sha "$sha" --arg kind "$kind" --argjson deps "$deps" \
      '{name:$name, org:$org, repo:$repo, source:$source, branch:$branch, sha:$sha, kind:$kind, directdeps:$deps}')")
}

# Everything above only defines; sourcing the script (hack/test.sh does) stops
# here, before any network access.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi

SKIP="k8s ecosystem playground jsonnet-training-course"
repos_json="$(for p in 1 2 3 4; do api "orgs/jsonnet-libs/repos?per_page=100&page=$p"; done | jq -s 'add | map(select(.archived==false and .fork==false))')"
emit=()

# name -> upstream GitHub description, captured once so the spaces/punctuation in
# descriptions never have to flow through the tab-separated read loop below. The
# final assembly jq merges this onto each freshly-discovered entry by name.
descmap="$(echo "$repos_json" | jq 'map({key:.name, value:(.description // "")}) | from_entries')"
gdesc="$(api repos/grafana/grafonnet | jq -r '.description // ""')" || gdesc=""
descmap="$(echo "$descmap" | jq --arg d "$gdesc" '. + {grafonnet:$d}')"

while IFS=$'\t' read -r name branch; do
  case " $SKIP " in *" $name "*) continue;; esac
  add "$name" jsonnet-libs "$name" "$branch"
done < <(echo "$repos_json" | jq -r '.[] | "\(.name)\t\(.default_branch)"')

# grafonnet: grafana org, gen/grafonnet-vX layout. A failed fetch drops it for
# this run, and the superset merge below preserves its last manifest entry.
if gbranch="$(api repos/grafana/grafonnet | jq -er '.default_branch')"; then
  add grafonnet grafana grafonnet "$gbranch" grafonnet-gen
else
  drop grafonnet "repository fetch failed"
fi

echo "discovered ${#emit[@]} libraries this run (fresh; before superset merge with the committed manifest)" >&2

# Never drop a library. An archived or transiently-unreachable upstream stops
# producing new SHAs, but its last-built image stays pullable, so the library is
# still consumable — keep it in the manifest. Fresh discovery wins per name
# (updated SHA/closure); any library in the committed manifest this run did not
# rediscover, including one with any failed read, is preserved verbatim with its
# SHA, kind and closure. The output is therefore always a superset of
# OLD_MANIFEST, so a transient discovery failure can never silently remove a
# published library (and the joi chart's sync, which mirrors this, can't either).
# To retire a library for good, delete its entry from libraries.json by hand:
# discovery won't resurrect it, since it's neither freshly found nor in the file.
OLD_MANIFEST="${OLD_MANIFEST:-libraries.json}"
old_json='[]'
[ -f "$OLD_MANIFEST" ] && old_json="$(cat "$OLD_MANIFEST")"

# Resolve each fresh library's transitive closure, keep only deps that are
# themselves JOI libraries, drop the raw directdeps, then union in the preserved
# old-only entries (already in final shape). The graph holds the preserved
# entries too, with their closure as edges: a preserved closure is already
# transitive, so a dependency dropped this run stays in the closures of the
# libraries that need it. With no fresh entry printf prints one empty line,
# which jq -s reads as [].
printf '%s\n' ${emit[@]+"${emit[@]}"} | jq -s --argjson old "$old_json" --argjson desc "$descmap" '
  map(.name) as $names
  | [ $old[] | select(.name as $n | $names | index($n) | not) ] as $kept
  | (map({key:.name, value:(.directdeps // [])})
     + ($kept | map({key:.name, value:(.closure // [])})) | from_entries) as $g
  | def closure($n):
      def grow($a): ([$a[] | $g[.] // []] | add) as $m | ($a + $m | unique) as $x
        | if $x == $a then $a else grow($x) end;
      (grow([$n]) - [$n]);
    (map(. + {closure: ([closure(.name)[] | select($g[.] != null)] | sort),
              description: ($desc[.name] // .description // "")} | del(.directdeps))) as $fresh
  | $fresh + $kept
  | sort_by(.name)
'
