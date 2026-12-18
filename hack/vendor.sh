#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Vendor one library with jb and stage exactly the tree its image publishes into
# OUT_DIR. The Containerfile's builder stage runs this and copies OUT_DIR into
# the scratch image with a single COPY, so whatever lands in OUT_DIR is the
# image's one layer; running it outside a container builder reproduces that
# layer on disk. The build args arrive as environment variables of the same
# names (see the Containerfile for their meaning).
#
#   JB_PKGS=... COPY_PATH=... hack/vendor.sh OUT_DIR
set -euo pipefail

out="${1:?usage: vendor.sh OUT_DIR}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
: "${JB_PKGS:?JB_PKGS is required}" "${COPY_PATH:?COPY_PATH is required}"
LATEST_DIR="${LATEST_DIR:-}"
LATEST_TARGET="${LATEST_TARGET:-}"
JB_REF="${JB_REF:-}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

jb init
read -r -a pkgs <<<"$JB_PKGS"
for pkg in "${pkgs[@]}"; do
  if [ -n "$JB_REF" ]; then jb install "${pkg}@${JB_REF}"; else jb install "$pkg"; fi
done

# Synthesize the rolling "latest" alias so consumers can import a pinned version
# OR "latest" and not care — the same trick grafonnet uses.
if [ -n "$LATEST_DIR" ]; then
  mkdir -p "vendor/${LATEST_DIR}"
  printf "import '%s'\n" "$LATEST_TARGET" >"vendor/${LATEST_DIR}/main.libsonnet"
fi

# Only the library's own subtree: dependencies ship as their own JOI images.
mkdir -p "${out}/$(dirname "$COPY_PATH")"
cp -R "vendor/${COPY_PATH}" "${out}/${COPY_PATH}"
