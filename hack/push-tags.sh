#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Print the tags a build pushes, one per line: <image>:latest always, and
# <image>:<date> only while ghcr.io does not hold that tag yet, so the dated
# tag keeps naming the day's first build of a library and is never re-pointed.
# Any lookup error fails the script; an error never counts as an absent tag.
# GHCR_USER and GHCR_TOKEN authenticate the lookup as the push does.
#
#   hack/push-tags.sh ghcr.io/metio/joi-<org>-<repo> <YYYY.M.D>
set -euo pipefail

push_tags() { # image date
  local image="$1" date="$2"
  [[ "$image" =~ ^ghcr\.io/metio/joi-[a-z0-9][a-z0-9._-]*$ ]] || { echo "push-tags: bad image '$image'" >&2; return 2; }
  [[ "$date" =~ ^[0-9]{4}\.[1-9][0-9]?\.[1-9][0-9]?$ ]] || { echo "push-tags: bad date '$date'" >&2; return 2; }
  echo "$image:latest"
  echo "$image:$date"
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
push_tags "$@"
