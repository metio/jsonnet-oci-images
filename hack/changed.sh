#!/usr/bin/env bash
# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD
#
# Print the compact JSON array of the manifest entries the build workflow
# should (re)build, in manifest order. FORCE_ALL=true selects every entry.
#
#   hack/changed.sh new.json > changed.json
set -euo pipefail

# changed_set <manifest>: entries whose SHA differs from the committed manifest
# OLD_MANIFEST (default libraries.json), or every entry when FORCE_ALL=true.
changed_set() {
  if [ "${FORCE_ALL:-}" = "true" ]; then
    jq -c '.' "$1"
    return
  fi
  jq -c --slurpfile old "${OLD_MANIFEST:-libraries.json}" \
    '(reduce ($old[0][]?) as $e ({}; .[$e.name]=$e.sha)) as $o
     | [ .[] | select(.sha != ($o[.name] // "")) ]' "$1"
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi
changed_set "$1"
