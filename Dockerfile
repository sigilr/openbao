# Copyright (c) HashiCorp, Inc.

# SPDX-License-Identifier: MPL-2.0

# This is a helper stage that ensures the binary layer is always the same, no
# matter which base image it is copied into:
#
# 1. Always use /usr/bin/bao, not /bin/bao etc.
# 2. Apply the same file permissions across the /usr and /usr/bin directories.
#    Specifically, UBI is missing an u+w bit on /usr/bin that Alpine and
#    Distroless have.
#
# Together with SOURCE_DATE_EPOCH and rewrite-timestamp, this results in an
# identical binary layer digest across all distributions below, i.e., a given
# release binary is only ever pushed to a registry once, even if there is more
# than one container image flavor packaging it.
FROM scratch AS bin
ARG TARGETARCH
# BIN_SRC defaults to the per-arch layout the upstream release tooling stages
# (bin/${TARGETARCH}/bao). goreleaser (goreleaser.sigilr.yaml) copies the binary
# flat into the build context root, so it overrides this with --build-arg=BIN_SRC=bao.
ARG BIN_SRC=bin/${TARGETARCH}/bao
COPY --chmod=555 ${BIN_SRC} /usr/bin/bao

# Fetches the openbao-plugins binaries (auth, secrets and KMS/auto-unseal
# plugins) listed in .release/docker/openbao-plugins/plugins.txt, so the
# images can use them without registry or internet access at runtime. Every
# archive is checked against the sha256 pinned in checksums.txt. Runs on the
# build platform; it only downloads and unpacks, so no emulation is needed.
#
# /out/static holds the statically linked plugins plus plugins.hcl, which
# registers them via declarative plugin configuration; /out/cgo holds the
# glibc-linked ones (pkcs11) plus plugins-cgo.hcl. See fetch.sh.
FROM --platform=$BUILDPLATFORM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS plugins
ARG TARGETARCH
ARG PLUGINS_SRC=.release/docker/openbao-plugins
RUN apk add --no-cache curl
COPY ${PLUGINS_SRC}/ /src/
RUN sh /src/fetch.sh /src /out "$TARGETARCH"

# This is {docker.io,quay.io,ghcr.io}/openbao/openbao.
FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS default

# DOCKER_ENTRYPOINT defaults to the in-repo path the upstream tooling builds
# from. goreleaser flattens extra_files into the context root, so it overrides
# this with --build-arg=DOCKER_ENTRYPOINT=docker-entrypoint.sh.
ARG DOCKER_ENTRYPOINT=.release/docker/docker-entrypoint.sh

COPY LICENSE /licenses/mozilla.txt

# Create a non-root user to run the software.
RUN addgroup openbao && adduser -S -G openbao openbao

RUN apk add --no-cache ca-certificates libcap su-exec dumb-init tzdata gcompat

# Copy the binary stage.
COPY --from=bin . /
RUN ln -s /usr/bin/bao /usr/bin/vault

# /openbao/logs is made available to use as a location to store audit logs, if
# desired; /openbao/file is made available to use as a location with the file
# storage backend, if desired; the server will be started with /openbao/config
# as the configuration directory so you can add additional config files in that
# location.
RUN mkdir -p /openbao/logs && \
    mkdir -p /openbao/file && \
    mkdir -p /openbao/config && \
    chown -R openbao:openbao /openbao

# Bundled openbao-plugins. The entrypoint loads /openbao/config, which picks up
# plugins.hcl / plugins-cgo.hcl and registers them on startup. If you supply
# your own config elsewhere, include those files (or equivalent stanzas).
COPY --from=plugins /out/static/usr/lib/openbao/plugins/ /usr/lib/openbao/plugins/
COPY --from=plugins /out/static/openbao/config/plugins.hcl /openbao/config/plugins.hcl
COPY --from=plugins /out/cgo/usr/lib/openbao/plugins/ /usr/lib/openbao/plugins/
COPY --from=plugins /out/cgo/openbao/config/plugins-cgo.hcl /openbao/config/plugins-cgo.hcl

# 8200/tcp is the primary interface that applications use to interact with
# OpenBao.
EXPOSE 8200

# 50053/tcp is the relay proxy gRPC server (`bao relay init`) that spoke
# clusters connect to over mTLS. This is the conventional relay port; the actual
# port is whatever `-hub-endpoint=host:port` advertises, so remap as needed.
EXPOSE 50053

# Use the OpenBao user as the default user for starting this container.
USER openbao

# The entry point script uses dumb-init as the top-level process to reap any
# zombie processes created by OpenBao sub-processes.
COPY ${DOCKER_ENTRYPOINT} /usr/local/bin/docker-entrypoint.sh
ENTRYPOINT ["docker-entrypoint.sh"]

# By default you'll get a single-node development server that stores everything
# in RAM and bootstraps itself. Don't use this configuration for production.
CMD ["server", "-dev", "-dev-no-store-token"]


# This is {docker.io,quay.io,ghcr.io}/openbao/openbao-ubi.
FROM registry.access.redhat.com/ubi10-minimal:10.3@sha256:45b15b88980995a4939b33dfbdfdb2a5998198d478947ee1e1477d08425a1f25 AS ubi

COPY LICENSE /licenses/mozilla.txt

# Overwrite Red Hat-specific labels present on the UBI base image.
LABEL io.k8s.description="OpenBao is a tool for securely accessing secrets" \
      io.k8s.display-name="OpenBao" \
      io.openshift.expose-services="8200/tcp:https"

# Set up ca-certificates & base tooling.
RUN microdnf install -y ca-certificates gnupg openssl libcap tzdata procps shadow-utils util-linux

# Create a non-root user to run the software.
RUN groupadd --gid 1000 openbao && \
    adduser --uid 100 --system -g openbao openbao && \
    usermod -a -G root openbao

# Copy the binary stage.
COPY --from=bin . /
RUN ln -s /usr/bin/bao /usr/bin/vault

# /openbao/logs is made available to use as a location to store audit logs, if
# desired; /openbao/file is made available to use as a location with the file
# storage backend, if desired; the server will be started with /openbao/config
# as the configuration directory so you can add additional config files in that
# location.
ENV HOME=/home/openbao
RUN mkdir -p /openbao/logs && \
    mkdir -p /openbao/file && \
    mkdir -p /openbao/config && \
    mkdir -p $HOME && \
    chown -R openbao /openbao && chown -R openbao $HOME && \
    chgrp -R 0 $HOME && chmod -R g+rwX $HOME && \
    chgrp -R 0 /openbao && chmod -R g+rwX /openbao

# Bundled openbao-plugins; see the default stage.
COPY --from=plugins /out/static/usr/lib/openbao/plugins/ /usr/lib/openbao/plugins/
COPY --from=plugins /out/static/openbao/config/plugins.hcl /openbao/config/plugins.hcl
COPY --from=plugins /out/cgo/usr/lib/openbao/plugins/ /usr/lib/openbao/plugins/
COPY --from=plugins /out/cgo/openbao/config/plugins-cgo.hcl /openbao/config/plugins-cgo.hcl

# 8200/tcp is the primary interface that applications use to interact with
# OpenBao.
EXPOSE 8200

# 50053/tcp is the relay proxy gRPC server (`bao relay init`) that spoke
# clusters connect to over mTLS. This is the conventional relay port; the actual
# port is whatever `-hub-endpoint=host:port` advertises, so remap as needed.
EXPOSE 50053

# Use the OpenBao user as the default user for starting this container.
USER openbao

# The entry point script uses dumb-init as the top-level process to reap any
# zombie processes created by OpenBao sub-processes.
COPY .release/docker/ubi-docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
ENTRYPOINT ["docker-entrypoint.sh"]

# By default you'll get a single-node development server that stores everything
# in RAM and bootstraps itself. Don't use this configuration for production.
CMD ["server", "-dev", "-dev-no-store-token"]


# This is {docker.io,quay.io,ghcr.io}/openbao/openbao-distroless.
FROM gcr.io/distroless/static:nonroot@sha256:aafe993665bf6200db38a02c11a9351e782a84b6a45e7f33b6695638c88e3931 AS distroless

COPY LICENSE /licenses/mozilla.txt

# Copy the binary stage.
COPY --from=bin . /

# Bundled openbao-plugins, statically linked ones only (no libc here, so the
# glibc-linked pkcs11 plugin is left out). There is no entrypoint script to
# load /openbao/config, so pass -config=/openbao/config/plugins.hcl alongside
# your own configuration to register them.
COPY --from=plugins /out/static/usr/lib/openbao/plugins/ /usr/lib/openbao/plugins/
COPY --from=plugins /out/static/openbao/config/plugins.hcl /openbao/config/plugins.hcl

# 8200/tcp is the primary interface that applications use to interact with
# OpenBao.
EXPOSE 8200

# 50053/tcp is the relay proxy gRPC server (`bao relay init`) that spoke
# clusters connect to over mTLS. This is the conventional relay port; the actual
# port is whatever `-hub-endpoint=host:port` advertises, so remap as needed.
EXPOSE 50053

# By default you'll get a single-node development server that stores everything
# in RAM and bootstraps itself. Don't use this configuration for production.
ENTRYPOINT ["/usr/bin/bao"]
CMD ["server", "-dev", "-dev-no-store-token", "-config=/openbao/config/plugins.hcl"]
