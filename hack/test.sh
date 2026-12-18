#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Checks that imports which resolve in a jb vendor tree also resolve across JOI
# images. Needs jq, jb, jsonnet and network access to GitHub; GITHUB_TOKEN is
# optional and only lifts the API rate limit.
#
#   hack/test.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failed=0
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

exit "$failed"
