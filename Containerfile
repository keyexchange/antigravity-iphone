# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# Linux test image: the Swift 6.1 toolchain plus Node.js, so the Swift tests
# can start the real bridge. Used by `make test-swift`.
#
#   podman build -t localhost/agm-test:1 -f Containerfile .
FROM docker.io/library/node:22-bookworm-slim AS node
FROM docker.io/library/swift:6.1-noble
COPY --from=node /usr/local/bin/node /usr/local/bin/node
RUN node --version
