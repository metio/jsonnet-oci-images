#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Runs hack/discover.sh against a fake GitHub: a curl stub on PATH serves each
# URL from a fixture file and fails like a 404 for every URL without one. Needs
# only bash and jq. DISCOVER names another discover.sh to run the cases against.
#
#   hack/test-discover.sh
# The jq filters below are single-quoted on purpose: $old and $m are jq variables.
# shellcheck disable=SC2016
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
discover="${DISCOVER:-$here/discover.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failed=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; failed=1; }

# An absolute directory, so the stub still shadows the real curl, which would
# retry against GitHub, after discover.sh changes directory.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${!#}"
echo "$url" >>"$FAKE_ROOT/requests.log"
f="$FAKE_ROOT/${url#https://}.body"
[ -f "$f" ] || exit 22
cat "$f"
STUB
chmod +x "$tmp/bin/curl"

S1=1111111111111111111111111111111111111111
S2=2222222222222222222222222222222222222222
OLD=0000000000000000000000000000000000000000

put() { # url-without-scheme body
  mkdir -p "$(dirname "$root/$1")"
  printf '%s' "$2" >"$root/$1.body"
}
new_case() { # names listed in the jsonnet-libs org...
  root="$tmp/case$((++n))"
  mkdir -p "$root"
  put "api.github.com/orgs/jsonnet-libs/repos?per_page=100&page=1" \
    "$(jq -nc '$ARGS.positional | map({name:., default_branch:"main", archived:false, fork:false, description:""})' --args "$@")"
  local p
  for p in 2 3 4; do put "api.github.com/orgs/jsonnet-libs/repos?per_page=100&page=$p" '[]'; done
}
commit() { put "api.github.com/repos/$1/$2/commits/$3" "{\"sha\":\"$4\"}"; } # org repo branch sha
tree() { # org repo ref paths...
  local org="$1" repo="$2" ref="$3"; shift 3
  put "api.github.com/repos/$org/$repo/git/trees/$ref?recursive=1" \
    "$(jq -nc '{truncated:false, tree:($ARGS.positional | map({path:.}))}' --args "$@")"
}
# The tree at a SHA, also served by branch, so a discover.sh that reads the
# branch tree sees the same commit.
trees() { tree "$@"; tree "$1" "$2" main "${@:4}"; }
blob() { put "raw.githubusercontent.com/$1/$2/$3/$4" "$5"; } # org repo sha path body
entry() { # name sha closure-json [kind] [org]
  local org="${5:-jsonnet-libs}"
  jq -nc --arg n "$1" --arg s "$2" --argjson c "$3" --arg k "${4:-single}" --arg o "$org" \
    '{name:$n, org:$o, repo:$n, source:"https://github.com/\($o)/\($n)", branch:"main", sha:$s, kind:$k, closure:$c, description:""}'
}
old() { jq -s . >"$root/old.json"; } # entries on stdin
run() {
  rc=0
  (cd "$root" && PATH="$tmp/bin:$PATH" FAKE_ROOT="$root" GITHUB_TOKEN=test OLD_MANIFEST=old.json \
    "$BASH" "$discover" >"$root/out.json" 2>"$root/err.log") || rc=$?
}
check() { # description jq-filter over the output (with $old bound)
  if [ "$rc" -eq 0 ] && jq -e --slurpfile old "$root/old.json" "$2" "$root/out.json" >/dev/null 2>&1; then
    pass "$1"
  else
    fail "$1 (exit $rc)"; sed 's/^/     /' "$root/err.log" >&2
  fi
}
n=0

# One repository whose commits fetch fails, and one answering without a SHA,
# keep their committed entries; the rest of the run goes on.
new_case alpha beta gamma
commit jsonnet-libs alpha main "$S1"; trees jsonnet-libs alpha "$S1" main.libsonnet
blob jsonnet-libs alpha "$S1" main.libsonnet '{}'
put api.github.com/repos/jsonnet-libs/gamma/commits/main '{}'
for r in beta gamma; do tree jsonnet-libs $r main main.libsonnet; done
{ entry beta "$OLD" '[]'; entry gamma "$OLD" '[]'; } | old
run
check "discover: a failed commits fetch keeps the committed entry" '
  ($old[0] | map({key:.name, value:.}) | from_entries) as $o
  | (map({key:.name, value:.}) | from_entries) as $m
  | $m.alpha.sha == "'"$S1"'" and $m.beta == $o.beta and $m.gamma == $o.gamma
    and all(.[]; .sha | test("^[0-9a-f]{40}$"))'

# The same for grafonnet.
new_case
put api.github.com/repos/grafana/grafonnet '{"default_branch":"main","description":""}'
tree grafana grafonnet main gen/grafonnet-v1/main.libsonnet
entry grafonnet "$OLD" '[]' grafonnet-gen grafana | old
run
check "discover: a failed grafonnet commits fetch keeps the committed entry" '. == $old[0]'

# Kind and SHA come from the same commit even when the branch moves between reads.
new_case alpha
tree jsonnet-libs alpha main main.libsonnet
commit jsonnet-libs alpha main "$S2"
tree jsonnet-libs alpha "$S2" 1.0/main.libsonnet 1.1/main.libsonnet
blob jsonnet-libs alpha "$S2" 1.1/main.libsonnet '{}'
echo -n | old
run
check "discover: the tree is read at the resolved SHA" \
  '.[0].kind == "multi" and .[0].sha == "'"$S2"'"'
if grep -q 'git/trees/main' "$root/requests.log"; then fail "discover: no tree is read by branch"
else pass "discover: no tree is read by branch"; fi

# A dependency kept from the committed manifest stays in a fresh closure,
# together with its own preserved closure.
new_case lib dep
commit jsonnet-libs lib main "$S1"; trees jsonnet-libs lib "$S1" main.libsonnet jsonnetfile.json
blob jsonnet-libs lib "$S1" main.libsonnet '{}'
blob jsonnet-libs lib "$S1" jsonnetfile.json \
  '{"dependencies":[{"source":{"git":{"remote":"https://github.com/jsonnet-libs/dep.git"}}}]}'
{ entry dep "$OLD" '["dep2"]'; entry dep2 "$OLD" '[]'; } | old
run
check "discover: a preserved dependency stays in the closure" '
  ($old[0] | map({key:.name, value:.}) | from_entries) as $o
  | (map({key:.name, value:.}) | from_entries) as $m
  | $m.lib.closure == ["dep","dep2"] and $m.dep == $o.dep and $m.dep2 == $o.dep2'

# A failed read of a jsonnetfile or an entry file keeps the committed entry.
new_case jlib ilib
commit jsonnet-libs jlib main "$S1"; trees jsonnet-libs jlib "$S1" main.libsonnet jsonnetfile.json
blob jsonnet-libs jlib "$S1" main.libsonnet '{}'
commit jsonnet-libs ilib main "$S1"; trees jsonnet-libs ilib "$S1" main.libsonnet
{ entry jlib "$OLD" '["dep"]'; entry ilib "$OLD" '["dep"]'; entry dep "$OLD" '[]'; } | old
run
check "discover: a failed dependency fetch keeps the committed entry" '. == ($old[0] | sort_by(.name))'
if [ "$(grep -c 'DROP (dependency fetch failed)' "$root/err.log")" -eq 2 ]; then
  pass "discover: a failed dependency fetch is logged as a DROP"
else fail "discover: a failed dependency fetch is logged as a DROP"; fi

# A jsonnetfile that does not parse is a property of the commit: its imports
# still count, and the library is recorded at its new SHA.
new_case lib dep
commit jsonnet-libs lib main "$S1"; trees jsonnet-libs lib "$S1" main.libsonnet jsonnetfile.json
blob jsonnet-libs lib "$S1" jsonnetfile.json 'not json'
blob jsonnet-libs lib "$S1" main.libsonnet "(import 'github.com/jsonnet-libs/dep/main.libsonnet')"
commit jsonnet-libs dep main "$S1"; trees jsonnet-libs dep "$S1" main.libsonnet
blob jsonnet-libs dep "$S1" main.libsonnet '{}'
echo -n | old
run
check "discover: an unparsable jsonnetfile still yields the imports" '
  (map({key:.name, value:.}) | from_entries) as $m
  | $m.lib.sha == "'"$S1"'" and $m.lib.closure == ["dep"]'

# A run that discovers nothing emits the committed manifest.
new_case alpha
{ entry zeta "$OLD" '[]'; entry alpha "$OLD" '[]'; } | old
run
check "discover: a run in which every library drops emits the committed manifest" \
  '. == ($old[0] | sort_by(.name))'

exit "$failed"
