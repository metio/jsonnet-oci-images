# SPDX-FileCopyrightText: The jsonnet-oci-images Authors
# SPDX-License-Identifier: 0BSD

# Generic, parameterized builder for every Jsonnet-OCI-Image. The discovery
# workflow passes the jb install targets + the subtree to publish, so there is
# one Containerfile for all libraries and zero per-library files to maintain.
#
#   JB_PKGS      space-separated jb packages to install (without @main), e.g.
#                "github.com/jsonnet-libs/k8s-libsonnet/1.34 .../1.35"
#   COPY_PATH    the library's own subtree under vendor/ to publish (deps are
#                excluded — they ship as their own JOI images, the operator
#                importer resolves cross-library), e.g.
#                "github.com/jsonnet-libs/k8s-libsonnet"
#   LATEST_DIR   optional synthesized "latest" alias dir (the grafonnet trick),
#                e.g. "github.com/jsonnet-libs/k8s-libsonnet/latest"
#   LATEST_TARGET  what that alias imports, e.g.
#                "github.com/jsonnet-libs/k8s-libsonnet/1.35/main.libsonnet"
#   JB_REF       optional commit SHA (or ref) to pin every install to. Empty
#                tracks the upstream default branch; the discovery workflow
#                records each upstream's current HEAD SHA in libraries.json and
#                threads it through here, so a new upstream commit produces a
#                new, reproducible build (there is no Renovate for library
#                versions — discovery is the source of truth).
#   ALIASES      optional space-separated "name=path" pairs: jb legacy import
#                names (from hack/legacy-imports.json) the image also carries
#                at its root as a copy of the library's own path, e.g.
#                "doc-util=github.com/jsonnet-libs/docsonnet/doc-util"
ARG JB_PKGS
ARG COPY_PATH
ARG LATEST_DIR=""
ARG LATEST_TARGET=""
ARG JB_REF=""
ARG ALIASES=""

# The builder only emits arch-independent Jsonnet text, so pin it to the native
# build platform ($BUILDPLATFORM). A multi-arch push then runs jb exactly once
# (no QEMU emulation per target arch); only the empty scratch runtime stage below
# takes $TARGETPLATFORM, which is what stamps each manifest's architecture.
FROM --platform=$BUILDPLATFORM docker.io/library/golang:latest@sha256:69a66737734b5ce5a8fd0d5f4a6f2cfa052d4c5771d9617947b0603680551deb AS jb
RUN go install -a github.com/jsonnet-bundler/jsonnet-bundler/cmd/jb@latest

ARG JB_PKGS
ARG COPY_PATH
ARG LATEST_DIR
ARG LATEST_TARGET
ARG JB_REF
ARG ALIASES
# hack/vendor.sh holds the whole vendor-and-stage step; the ARGs above reach it
# as environment variables. Running it outside a container builder (hack/test.sh
# does) reproduces the image's layer on disk.
COPY hack/vendor.sh /usr/local/bin/joi-vendor
RUN joi-vendor /out

# Single COPY of the staged tree = exactly one layer (required so the image
# works as both an image-volume mount and a Flux OCIRepository source).
FROM scratch
COPY --from=jb /out/ /
# A scratch image inherits no user, so anything that did exec one of these would
# run as root — they carry Jsonnet text and no process, but the declaration costs
# nothing and keeps every image in the fleet answering the question the same way.
# USER is config metadata rather than a filesystem diff, so the single-layer
# contract above still holds: a built image reports exactly one RootFS layer.
USER 65532:65532