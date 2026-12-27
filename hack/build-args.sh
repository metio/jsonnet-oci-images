#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Print the generic Containerfile build args for one libraries.json entry (JSON
# on stdin or $1). Version subdirs are enumerated from the repo's git tree AT
# THE PINNED SHA, so a newly published upstream version is picked up with no
# manifest or pipeline edit. Output is KEY=VALUE lines (append to $GITHUB_ENV).
#
#   echo '<entry>' | hack/build-args.sh
set -euo pipefail

entry="$(cat "${1:-/dev/stdin}")"
name="$(jq -r .name <<<"$entry")"
org="$(jq -r .org <<<"$entry")"
repo="$(jq -r .repo <<<"$entry")"
sha="$(jq -r .sha <<<"$entry")"
kind="$(jq -r .kind <<<"$entry")"
base="github.com/${org}/${repo}"

# GITHUB_TOKEN is optional: without it the public API answers at a lower rate
# limit, which is enough for a local run.
api() {
  local auth=()
  [ -z "${GITHUB_TOKEN:-}" ] || auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  curl -fsSL "${auth[@]+"${auth[@]}"}" "https://api.github.com/$1"
}
# Version subdirs of $1 (a path prefix, "" = repo root) that hold a main.libsonnet.
versions_under() {
  local prefix="$1"
  api "repos/${org}/${repo}/git/trees/${sha}?recursive=1" \
    | jq -r '.tree[]?.path' \
    | sed -n "s#^${prefix}\([^/]*\)/main\.libsonnet\$#\1#p" \
    | grep -vE '^(_|\.|docs$)' | sort -uV
}

# Fill the array vers with versions_under $1. A read loop rather than mapfile,
# so the script also runs under the bash 3.2 macOS ships.
read_versions() {
  local v; vers=()
  while IFS= read -r v; do vers+=("$v"); done < <(versions_under "$1")
}

# Abort if no version subdirs were found — empty would crash the newest lookup under
# set -u, or (on a partial tree) silently pick a wrong newest for the latest
# alias. classify() already refused a truncated tree at discovery time; this is
# the build-time counterpart.
require_versions() {
  [ "$#" -gt 0 ] || { echo "build-args: no version subdirs found for ${name} at ${sha}" >&2; exit 1; }
}

echo "IMAGE=ghcr.io/metio/joi-${org}-${repo}"
echo "JB_REF=${sha}"
# Generated libraries import some dependencies by the legacy name jb links at the
# vendor root (import 'doc-util/main.libsonnet'). The library that owns such a
# path publishes it under its legacy name as well, so the import resolves from a
# root that mounts the images the way it does from a jb vendor tree.
legacy="$(dirname "${BASH_SOURCE[0]}")/legacy-imports.json"
echo "ALIASES=$(jq -r --arg base "${base}/" \
  '[to_entries[] | select(.value | startswith($base)) | "\(.key)=\(.value)"] | join(" ")' "$legacy")"

case "$kind" in
  single)
    echo "JB_PKGS=${base}"
    echo "COPY_PATH=${base}"
    ;;
  multi)
    read_versions ""
    require_versions "${vers[@]+"${vers[@]}"}"
    pkgs=(); for v in "${vers[@]}"; do pkgs+=("${base}/${v}"); done
    newest="${vers[${#vers[@]}-1]}"
    echo "JB_PKGS=${pkgs[*]}"
    echo "COPY_PATH=${base}"
    echo "LATEST_DIR=${base}/latest"
    echo "LATEST_TARGET=${base}/${newest}/main.libsonnet"
    ;;
  grafonnet-gen)
    read_versions "gen/"
    # Only the numbered releases count: upstream ships its own gen/grafonnet-latest
    # (a jb package pinned to a moving ref), which the synthesized alias replaces.
    keep=(); for v in "${vers[@]+"${vers[@]}"}"; do
      case "$v" in grafonnet-v[0-9]*) keep+=("$v") ;; esac
    done
    vers=("${keep[@]+"${keep[@]}"}")
    require_versions "${vers[@]+"${vers[@]}"}"
    pkgs=(); for v in "${vers[@]}"; do pkgs+=("${base}/gen/${v}"); done
    # newest grafonnet-vX by the numeric suffix
    newest="$(printf '%s\n' "${vers[@]}" | sed 's/^grafonnet-v//' | sort -V | tail -1)"
    echo "JB_PKGS=${pkgs[*]}"
    echo "COPY_PATH=${base}/gen"
    echo "LATEST_DIR=${base}/gen/grafonnet-latest"
    echo "LATEST_TARGET=${base}/gen/grafonnet-v${newest}/main.libsonnet"
    ;;
  *)
    echo "build-args: unknown kind '${kind}' for ${name}" >&2; exit 1;;
esac
