#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Print the compact JSON array of the manifest entries the build workflow
# should (re)build, in manifest order: every entry whose :latest image on
# ghcr.io does not carry the entry's SHA as its org.opencontainers.image.revision
# label. Comparing against what is published rather than the committed manifest
# retries a library whose last build failed. FORCE_ALL=true selects every entry.
#
#   hack/changed.sh new.json > changed.json
set -euo pipefail

# ghcr <path> [accept]: prints the body of a 2xx answer. Returns 22 for a 403
# (the token endpoint's answer for a package that does not exist) or a 404 (no
# such tag), and 1 for any other failure. The status is read from the response
# rather than from curl -f, whose exit code for an HTTP error differs between
# curl builds over HTTP/2. Only timeouts, 408, 429 and 5xx are retried. The body
# goes to a file, which curl truncates before a retry, so the body of a retried
# answer is never printed.
ghcr() {
  local auth=() file code status=0
  [ -n "${GHCR_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GHCR_TOKEN")
  file="$(mktemp)"
  code="$(curl -sSL --connect-timeout 10 --max-time 30 \
    --retry 4 --retry-connrefused --retry-delay 0 --retry-max-time 60 \
    ${auth[@]+"${auth[@]}"} -H "Accept: ${2:-application/json}" \
    -o "$file" -w '%{http_code}' "https://ghcr.io/$1")" || code=000
  case "$code" in
    2??) cat "$file" ;;
    403 | 404) status=22 ;;
    *) status=1 ;;
  esac
  rm -f "$file"
  return "$status"
}

# published_sha <org> <repo>: the revision label of :latest, or nothing when the
# image or the label is absent; non-zero when a request failed otherwise.
published_sha() {
  local name="metio/joi-$1-$2" status=0 body digest config
  local types='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  # The token endpoint answers 403 for a package that does not exist.
  body="$(ghcr "token?scope=repository:$name:pull" 2>/dev/null)" || status=$?
  [ "$status" = 22 ] && return 0
  [ "$status" = 0 ] || return 1
  GHCR_TOKEN="$(jq -r '.token // empty' <<<"$body")"
  status=0
  body="$(ghcr "v2/$name/manifests/latest" "$types" 2>/dev/null)" || status=$?
  [ "$status" = 22 ] && return 0
  [ "$status" = 0 ] || return 1
  if jq -e '.manifests' <<<"$body" >/dev/null; then
    digest="$(jq -r 'first(.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest) // empty' <<<"$body")"
    [ -n "$digest" ] || return 0
    body="$(ghcr "v2/$name/manifests/$digest" "$types" 2>/dev/null)" || return 1
  fi
  config="$(jq -r '.config.digest // empty' <<<"$body")"
  [ -n "$config" ] || return 0
  body="$(ghcr "v2/$name/blobs/$config" 2>/dev/null)" || return 1
  jq -r '.config.Labels["org.opencontainers.image.revision"] // empty' <<<"$body"
}

# changed_set <manifest>: the decision. A lookup that fails or prints anything
# but the entry's SHA counts as changed, so a flaky registry costs a needless
# rebuild and never a missed one. After three consecutive failed lookups the
# rest count as changed unlooked, which bounds the step during a ghcr.io outage.
changed_set() {
  if [ "${FORCE_ALL:-}" = "true" ]; then
    jq -c '.' "$1"
    return
  fi
  local name org repo sha got fails=0 picked=()
  # fd 3 keeps the curl calls from consuming the manifest.
  while IFS=$'\t' read -r name org repo sha <&3; do
    if [ "$fails" -ge 3 ]; then
      picked+=("$name")
      continue
    fi
    # org and repo are upstream data that go into a URL.
    if ! [[ $org =~ ^[a-z0-9][a-z0-9._-]*$ && $repo =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
      echo "changed: $name: unsafe name, not looked up" >&2
      picked+=("$name")
      continue
    fi
    if got="$(published_sha "$org" "$repo")"; then
      fails=0
      # Without a SHA to compare, a missing image would equal the empty string.
      [ -n "$sha" ] && [ "$got" = "$sha" ] && continue
      if [ -n "$got" ]; then echo "changed: $name: published $got" >&2
      else echo "changed: $name: not published or no label" >&2; fi
    else
      fails=$((fails + 1))
      echo "changed: $name: lookup failed" >&2
      [ "$fails" -ge 3 ] && echo "changed: three lookups failed in a row, counting the rest as changed" >&2
    fi
    picked+=("$name")
  done 3< <(jq -r '.[] | [.name, .org, .repo, .sha] | @tsv' "$1")
  jq -c '($ARGS.positional) as $p | [ .[] | select(.name as $n | $p | index($n)) ]' "$1" --args -- \
    ${picked[@]+"${picked[@]}"}
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
changed_set "$1"
