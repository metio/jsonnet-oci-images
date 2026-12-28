#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Checks that imports which resolve in a jb vendor tree also resolve across JOI
# images. Needs jq, jb, jsonnet and network access to GitHub; GITHUB_TOKEN is
# optional and only lifts the API rate limit. The build-args case for the
# grafonnet latest alias runs against a curl stub and needs only jq.
#
#   hack/test.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failed=0
"$here/test-discover.sh" || failed=1
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; failed=1; }

# Manifest entries pinned to upstream commits whose generated code imports
# docsonnet by jb's legacy name, as `import 'doc-util/main.libsonnet'`.
docsonnet='{"name":"docsonnet","org":"jsonnet-libs","repo":"docsonnet","sha":"bf6f08ae02a51c48bdcec4629b1c1a5a62c6f803","kind":"multi"}'
certmanager='{"name":"cert-manager-libsonnet","org":"jsonnet-libs","repo":"cert-manager-libsonnet","sha":"564e14d00bcbeb3ca797ff158fb96b09def8314d","kind":"multi"}'

# Discovery: a library that imports doc-util depends on docsonnet even when it
# ships no jsonnetfile.json, so the joi chart enables docsonnet alongside it.
discover_case() (
  # shellcheck source=hack/discover.sh
  source "$here/discover.sh"
  raw() { # serve a cert-manager-libsonnet-shaped tree instead of GitHub
    case "$1" in
      */1.21/gen.libsonnet)
        printf '%s\n' '{' "  local d = (import 'doc-util/main.libsonnet')," \
          "  '#':: d.pkg(name='cert_manager', url='', help='')," '}' ;;
      */1.21/main.libsonnet) echo "(import 'gen.libsonnet')" ;;
      *) return 22 ;;
    esac
  }
  paths=$'1.20/gen.libsonnet\n1.20/main.libsonnet\n1.21/gen.libsonnet\n1.21/main.libsonnet\nREADME.md'
  deps="$(direct_deps jsonnet-libs cert-manager-libsonnet 564e14d "$paths")"
  jq -e 'index("docsonnet")' <<<"$deps" >/dev/null
)
if discover_case; then pass "discover: doc-util import makes docsonnet a dependency"
else fail "discover: doc-util import makes docsonnet a dependency"; fi


# Tags: the dated tag is pushed only while ghcr.io does not hold it, and every
# lookup error fails before anything is pushed. ghcr_get is stubbed by path:
# the token request answers $tok_status, the manifest request $man_status with
# body $man_body (or exit status $man_rc); validation cases pass no status and
# must never reach ghcr_get.
tags_case() ( # expected-output-or-FAIL image date tok_status man_status man_body [man_rc]
  # shellcheck source=hack/push-tags.sh
  source "$here/push-tags.sh"
  want="$1" image="$2" date="$3" tok_status="$4" man_status="$5" man_body="$6" man_rc="${7:-0}"
  ghcr_get() {
    : >"$tmp/ghcr-called"
    case "$1" in
      token\?*) printf '{"token":"t"}' >"$2"; echo "$tok_status" ;;
      v2/*/manifests/*) printf '%s' "$man_body" >"$2"; echo "$man_status"; return "$man_rc" ;;
      *) echo "unexpected path $1" >&2; exit 99 ;;
    esac
  }
  rm -f "$tmp/ghcr-called"
  if out="$(push_tags "$image" "$date" 2>/dev/null)"; then
    [ "$want" != FAIL ] && [ "$out" = "$want" ]
  else
    [ "$want" = FAIL ] && [ -z "$out" ] && { [ -n "$man_status" ] || [ ! -e "$tmp/ghcr-called" ]; }
  fi
)
tags_check() { # description args...
  local d="$1"; shift
  if tags_case "$@"; then pass "tags: $d"; else fail "tags: $d"; fi
}
img=ghcr.io/metio/joi-a-b
unknown='{"errors":[{"code":"MANIFEST_UNKNOWN"}]}'
tags_check "a present dated tag is not re-pointed" "$img:latest" "$img" 2026.12.23 200 200 '{}'
tags_check "an absent dated tag (MANIFEST_UNKNOWN) is pushed" "$img:2026.12.23"$'\n'"$img:latest" "$img" 2026.12.23 200 404 "$unknown"
tags_check "an absent dated tag (NAME_UNKNOWN) is pushed" "$img:2026.12.23"$'\n'"$img:latest" "$img" 2026.12.23 200 404 '{"errors":[{"code":"NAME_UNKNOWN"}]}'
tags_check "a refused token fails" FAIL "$img" 2026.12.23 403 404 "$unknown"
tags_check "a 401 manifest answer fails" FAIL "$img" 2026.12.23 200 401 '{}'
tags_check "a 500 manifest answer fails" FAIL "$img" 2026.12.23 200 500 '{}'
tags_check "a transport failure fails" FAIL "$img" 2026.12.23 200 000 '' 7
tags_check "a 404 with an unknown body fails" FAIL "$img" 2026.12.23 200 404 'not found'
tags_check "an image with a slash is refused" FAIL ghcr.io/metio/joi-a/b 2026.12.23 '' '' ''
tags_check "a foreign registry is refused" FAIL docker.io/x/y 2026.12.23 '' '' ''
tags_check "an ISO date is refused" FAIL "$img" 2026-12-23 '' '' ''

# Workflow: a cell pushes by digest, signs, and only then points the tags from
# hack/push-tags.sh at the image, so a cell that fails before its end leaves
# :latest, and the revision label hack/changed.sh reads, on the old image. Runs
# queue instead of cancelling one another.
wf="$here/../.github/workflows/libraries.yml"
line_of() { grep -nE "^[^#]*$1" "$wf" | head -n 1 | cut -d: -f1; }
sign="$(line_of 'cosign sign ')" || sign=
retag="$(line_of 'imagetools create -t ')" || retag=
# shellcheck disable=SC2016 # the patterns are literal workflow expressions
if grep -q 'hack/push-tags.sh' "$wf" && grep -q 'push-by-digest=true' "$wf" \
  && ! grep -q ' tags: \${{ steps.tags.outputs.list }}' "$wf" \
  && grep -q 'TAGS: \${{ steps.tags.outputs.list }}' "$wf" \
  && ! grep -q 'IMAGE }}:\${{ needs.discover.outputs.date }}' "$wf" \
  && [ -n "$sign" ] && [ -n "$retag" ] && [ "$sign" -lt "$retag" ]; then
  pass "workflow: a build is pushed by digest, signed, and only then tagged"
else fail "workflow: a build is pushed by digest, signed, and only then tagged"; fi
conc="$(awk '/^concurrency:/{on=1; next} on && /^[^ ]/{exit} on' "$wf")"
if grep -Eq '^ +queue: max$' <<<"$conc" && ! grep -Eq 'cancel-in-progress: *true' <<<"$conc"; then
  pass "workflow: pending runs queue (queue: max) and none is cancelled"
else fail "workflow: pending runs queue (queue: max) and none is cancelled"; fi

# Build args: grafonnet ships its own gen/grafonnet-latest beside the numbered
# releases. The synthesized alias must import the newest numbered release, and
# jb must not install upstream's alias package. A curl stub serves the tree and
# fails for every other URL, so the case needs only jq.
grafonnet_case() (
  mkdir -p "$tmp/stub"
  cat >"$tmp/stub/curl" <<'STUB'
#!/usr/bin/env bash
case "${*: -1}" in
  https://api.github.com/repos/grafana/grafonnet/git/trees/*)
    printf '%s\n' gen/docs/main.libsonnet \
      gen/grafonnet-latest/jsonnetfile.json gen/grafonnet-latest/main.libsonnet \
      gen/grafonnet-v9.5.0/main.libsonnet gen/grafonnet-v10.0.0/main.libsonnet \
      gen/grafonnet-v13.0.0/main.libsonnet | jq -Rn '{truncated: false, tree: [inputs | {path: .}]}' ;;
  *) exit 22 ;;
esac
STUB
  chmod +x "$tmp/stub/curl"
  out="$(PATH="$tmp/stub:$PATH" "$here/build-args.sh" \
    <<<'{"name":"grafonnet","org":"grafana","repo":"grafonnet","sha":"9a6e669","kind":"grafonnet-gen"}')" || return 1
  gen=github.com/grafana/grafonnet/gen
  grep -qxF "LATEST_TARGET=$gen/grafonnet-v13.0.0/main.libsonnet" <<<"$out" || return 1
  grep -qxF "JB_PKGS=$gen/grafonnet-v9.5.0 $gen/grafonnet-v10.0.0 $gen/grafonnet-v13.0.0" <<<"$out" || return 1
)
if grafonnet_case; then pass "build-args: grafonnet latest alias imports the newest grafonnet-vX"
else fail "build-args: grafonnet latest alias imports the newest grafonnet-vX"; fi

# Images: stage docsonnet and cert-manager-libsonnet exactly as their images
# publish them into one root, the way the jaas chart mounts several libraries,
# and evaluate what a jb vendor tree evaluates.
root="$tmp/root"
for entry in "$docsonnet" "$certmanager"; do
  (
    while IFS= read -r line; do export "${line?}"; done < <("$here/build-args.sh" <<<"$entry")
    "$here/vendor.sh" "$root"
  ) >"$tmp/vendor.log" 2>&1 || { cat "$tmp/vendor.log" >&2; fail "vendor $(jq -r .name <<<"$entry")"; }
done

check_eval() { # description expression
  if out="$(jsonnet -J "$root" -e "$2" 2>&1)"; then pass "$1"; else fail "$1"; echo "$out" >&2; fi
}
check_eval "images: legacy import doc-util/main.libsonnet resolves" \
  "std.type(import 'doc-util/main.libsonnet')"
check_eval "images: cert-manager-libsonnet evaluates its doc-util import" \
  "(import 'github.com/jsonnet-libs/cert-manager-libsonnet/latest/main.libsonnet')['#']"

# Build matrix: hack/changed.sh selects every entry whose published :latest
# image does not carry the manifest SHA, with the registry lookup stubbed.
x='{"name":"x","org":"o","repo":"x","sha":"s2"}'
y='{"name":"y","org":"o","repo":"y","sha":"t1"}'
manifest() { printf '%s\n' "$@" | jq -s . >"$tmp/manifest.json"; }
calls="$tmp/calls"
changed_case() ( # description jq-assertion; stubs come from the caller's env
  # shellcheck source=hack/changed.sh
  source "$here/changed.sh"
  published_sha() {
    echo "$1/$2" >>"$calls"
    case "$STUB" in
      old) [ "$2" = x ] && echo s1 || echo t1 ;;
      same) [ "$2" = x ] && echo s2 || echo t1 ;;
      none) : ;;
      fail) return 1 ;;
      never) echo "published_sha called" >&2; return 1 ;;
    esac
  }
  : >"$calls"
  out="$(changed_set "$tmp/manifest.json" 2>/dev/null)"
  jq -e --slurpfile calls <(jq -R . "$calls" | jq -s .) "$2" <<<"$out" >/dev/null
)
check_changed() { # description stub assertion [FORCE_ALL]
  if FORCE_ALL="${4:-}" STUB="$2" changed_case "$1" "$3"; then pass "$1"; else fail "$1"; fi
}
manifest "$x" "$y"
check_changed "changed: a published SHA older than the manifest is rebuilt" old \
  '[.[].name] == ["x"]'
check_changed "changed: a published SHA equal to the manifest is skipped" same \
  '. == []'
check_changed "changed: an unpublished library is built" none \
  '[.[].name] == ["x","y"]'
check_changed "changed: a failed lookup counts as changed" fail \
  '[.[].name] == ["x","y"]'
check_changed "changed: FORCE_ALL selects every entry without a lookup" never \
  '[.[].name] == ["x","y"] and ($calls[0] | length) == 0' true
manifest "$x" "$y" '{"name":"a","org":"o","repo":"a","sha":"1"}' \
  '{"name":"b","org":"o","repo":"b","sha":"2"}' '{"name":"c","org":"o","repo":"c","sha":"3"}'
check_changed "changed: three failed lookups count the rest as changed unlooked" fail \
  'length == 5 and ($calls[0] | length) == 3'
manifest "$x" '{"name":"bad","org":"o","repo":"a/b","sha":"1"}'
check_changed "changed: an unsafe repo name is built without a lookup" same \
  '[.[].name] == ["bad"] and ($calls[0] | index("o/a/b")) == null'
manifest '{"name":"e","org":"o","repo":"e","sha":""}'
check_changed "changed: an unpublished library without a recorded SHA is built" none \
  '[.[].name] == ["e"]'
manifest '{"name":"-n","org":"o","repo":"x","sha":"s3"}'
check_changed "changed: a name that looks like a jq option is selected" old \
  '[.[].name] == ["-n"]'

# Request: ghcr maps the HTTP status to its exit code and prints only the body.
ghcr_case() ( # http-status curl-exit expected-exit expected-output
  # shellcheck source=hack/changed.sh
  source "$here/changed.sh"
  curl() {
    while [ $# -gt 0 ]; do
      if [ "$1" = -o ]; then echo body >"$2"; fi
      shift
    done
    printf '%s' "$http"
    return "$exit_code"
  }
  http="$1" exit_code="$2" status=0
  out="$(ghcr some/path)" || status=$?
  [ "$status" = "$3" ] && [ "$out" = "$4" ]
)
check_ghcr() { # description ghcr_case-arguments
  if ghcr_case "$2" "$3" "$4" "$5"; then pass "$1"; else fail "$1"; fi
}
check_ghcr "ghcr: 200 prints the body" 200 0 0 body
check_ghcr "ghcr: 403 is a missing package" 403 0 22 ""
check_ghcr "ghcr: 404 is a missing tag" 404 0 22 ""
check_ghcr "ghcr: 503 is a failed request" 503 0 1 ""
check_ghcr "ghcr: a transport error is a failed request" 000 28 1 ""

# Lookup: published_sha reads the label from the linux/amd64 manifest of an
# index that also lists an attestation manifest, and from a plain manifest.
published_case() ( # index|single
  # shellcheck source=hack/changed.sh
  source "$here/changed.sh"
  ghcr() {
    case "$1" in
      token\?*) echo '{"token":"t"}' ;;
      */manifests/latest)
        if [ "$SHAPE" = index ]; then
          echo '{"manifests":[{"digest":"sha256:att","platform":{"os":"unknown","architecture":"unknown"}},{"digest":"sha256:amd","platform":{"os":"linux","architecture":"amd64"}}]}'
        else echo '{"config":{"digest":"sha256:cfg"}}'; fi ;;
      */manifests/sha256:amd) echo '{"config":{"digest":"sha256:cfg"}}' ;;
      */blobs/sha256:cfg) echo '{"config":{"Labels":{"org.opencontainers.image.revision":"s2"}}}' ;;
      *) return 22 ;;
    esac
  }
  [ "$(published_sha o x)" = s2 ]
)
for shape in index single; do
  if SHAPE="$shape" published_case; then pass "changed: reads the revision label from an image manifest served as $shape"
  else fail "changed: reads the revision label from an image manifest served as $shape"; fi
done

exit "$failed"
