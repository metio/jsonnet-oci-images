#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Print the tags a build publishes, one per line in the order to apply them:
# <image>:<date> only while ghcr.io does not hold that tag yet, so the dated
# tag keeps naming the day's first build of a library and is never re-pointed,
# then <image>:latest always. :latest is last because hack/changed.sh reads its
# revision label as proof that the whole build succeeded.
# Any lookup error fails the script; an error never counts as an absent tag.
# GHCR_USER and GHCR_TOKEN authenticate the lookup as the push does.
#
#   hack/push-tags.sh ghcr.io/metio/joi-<org>-<repo> <YYYY.M.D>
set -euo pipefail

# One request to https://ghcr.io/<path>, body to <out-file>; prints the HTTP
# status and returns curl's exit status. The credentials reach curl as a config
# on standard input, never as an argument.
ghcr_get() { # path out-file
  local accept='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
  local -a args=(-sS --retry 4 --retry-connrefused --retry-delay 2 --retry-max-time 60
    -o "$2" -w '%{http_code}' -H "Accept: $accept")
  case "$1" in
    token\?*)
      printf 'user = "%s:%s"\n' "${GHCR_USER:-}" "${GHCR_TOKEN:-}" \
        | curl "${args[@]}" -K - "https://ghcr.io/$1" ;;
    *)
      printf 'header = "Authorization: Bearer %s"\n' "${GHCR_BEARER:-}" \
        | curl "${args[@]}" -K - "https://ghcr.io/$1" ;;
  esac
}

# Prints present or absent for <repo>:<tag>; anything else is an error.
tag_state() { # repo tag
  local repo="$1" tag="$2" body status
  body="$(mktemp)"
  if ! status="$(ghcr_get "token?service=ghcr.io&scope=repository:$repo:pull,push" "$body")" \
    || [ "$status" != 200 ] || ! GHCR_BEARER="$(jq -er '.token' "$body" 2>/dev/null)"; then
    echo "push-tags: token request for $repo answered ${status:-nothing}: $(head -c 300 "$body")" >&2
    rm -f "$body"; return 1
  fi
  export GHCR_BEARER
  if ! status="$(ghcr_get "v2/$repo/manifests/$tag" "$body")"; then
    echo "push-tags: manifest request for $repo:$tag failed (HTTP ${status:-none})" >&2
    rm -f "$body"; return 1
  fi
  case "$status" in
    200) echo present ;;
    404)
      if jq -e '[.errors[]?.code] | any(. == "MANIFEST_UNKNOWN" or . == "NAME_UNKNOWN")' "$body" >/dev/null 2>&1; then
        echo absent
      else
        echo "push-tags: $repo:$tag answered 404 without a known error code: $(head -c 300 "$body")" >&2
        rm -f "$body"; return 1
      fi ;;
    *)
      echo "push-tags: $repo:$tag answered $status: $(head -c 300 "$body")" >&2
      rm -f "$body"; return 1 ;;
  esac
  rm -f "$body"
}

push_tags() { # image date
  local image="$1" date="$2" state
  [[ "$image" =~ ^ghcr\.io/metio/joi-[a-z0-9][a-z0-9._-]*$ ]] || { echo "push-tags: bad image '$image'" >&2; return 2; }
  [[ "$date" =~ ^[0-9]{4}\.[1-9][0-9]?\.[1-9][0-9]?$ ]] || { echo "push-tags: bad date '$date'" >&2; return 2; }
  state="$(tag_state "${image#ghcr.io/}" "$date")" || return 1
  if [ "$state" = absent ]; then
    echo "$image:$date"
  else
    echo "::notice::$image:$date already names the day's first build and stays where it is" >&2
  fi
  echo "$image:latest"
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
push_tags "$@"
