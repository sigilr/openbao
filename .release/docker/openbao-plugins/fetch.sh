#!/bin/sh
# Copyright (c) AppsCode Inc.
# SPDX-License-Identifier: MPL-2.0
#
# Download, verify and stage the openbao-plugins binaries listed in
# plugins.txt for one linux target architecture, and generate the declarative
# plugin configuration that registers them. Runs inside the Dockerfile's
# `plugins` stage (busybox sh + curl).
#
# Usage: fetch.sh <src-dir> <out-dir> <TARGETARCH>
#
# Output layout (each tree is COPY'd onto / of an image):
#   <out>/static/usr/lib/openbao/plugins/openbao-plugin-<id>
#   <out>/static/openbao/config/plugins.hcl
#   <out>/cgo/usr/lib/openbao/plugins/openbao-plugin-<id>     (glibc plugins)
#   <out>/cgo/openbao/config/plugins-cgo.hcl
#
# Every archive must match the sha256 pinned in checksums.txt; nothing is
# trusted from the release page itself.

set -eu

src=$1
out=$2
arch=$3

PLUGIN_DIR=/usr/lib/openbao/plugins
BASE_URL=${OPENBAO_PLUGINS_BASE_URL:-https://github.com/openbao/openbao-plugins/releases/download}

case "$arch" in
amd64) suffix=amd64_v1 ;;
arm64) suffix=arm64_v8 ;;
arm) suffix=arm_6 ;;
ppc64le) suffix=ppc64le ;;
riscv64) suffix=riscv64_rva20u64 ;;
s390x) suffix=s390x ;;
*)
	echo "fetch.sh: unsupported TARGETARCH '$arch'" >&2
	exit 1
	;;
esac

for tree in static cgo; do
	mkdir -p "$out/$tree$PLUGIN_DIR" "$out/$tree/openbao/config"
done

static_hcl=$out/static/openbao/config/plugins.hcl
cgo_hcl=$out/cgo/openbao/config/plugins-cgo.hcl

cat >"$static_hcl" <<EOF
# Generated at image build time from .release/docker/openbao-plugins/plugins.txt.
# Registers the openbao-plugins binaries bundled in $PLUGIN_DIR.
#
# Mounts enabled without -plugin-version are pinned to the version below; use
# -plugin-version=latest if they should follow plugin upgrades in newer images.

plugin_directory     = "$PLUGIN_DIR"
plugin_auto_register = true
EOF
cat >"$cgo_hcl" <<EOF
# Generated at image build time from .release/docker/openbao-plugins/plugins.txt.
# Dynamically linked (glibc) plugins; absent from the distroless image.
EOF

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

grep -Ev '^[[:space:]]*(#|$)' "$src/plugins.txt" | while read -r id version type name flags; do
	bin=openbao-plugin-${id}_linux_${suffix}
	archive=$bin.tar.gz

	if ! grep -q "  $archive\$" "$src/checksums.txt"; then
		if [ "${flags:-}" = cgo ]; then
			echo "fetch.sh: $id has no linux/$arch build upstream; skipping"
			continue
		fi
		echo "fetch.sh: no pinned checksum for $archive; run scripts/update-openbao-plugins.sh" >&2
		exit 1
	fi

	tag=$id-$version
	echo "fetch.sh: $tag ($arch)"
	curl -fsSL --retry 5 --retry-all-errors -o "$work/$archive" "$BASE_URL/$tag/$archive"
	(cd "$work" && grep "  $archive\$" "$src/checksums.txt" | sha256sum -c -s) || {
		echo "fetch.sh: checksum mismatch for $archive" >&2
		exit 1
	}

	tree=static
	hcl=$static_hcl
	if [ "${flags:-}" = cgo ]; then
		tree=cgo
		hcl=$cgo_hcl
	fi

	dest=$out/$tree$PLUGIN_DIR/openbao-plugin-$id
	tar -xzf "$work/$archive" -C "$work" "$bin"
	mv "$work/$bin" "$dest"
	chmod 0555 "$dest"
	rm -f "$work/$archive"

	sum=$(sha256sum "$dest" | cut -d' ' -f1)
	cat >>"$hcl" <<EOF

plugin "$type" "$name" {
  command   = "openbao-plugin-$id"
  version   = "$version"
  sha256sum = "$sum"
}
EOF
done
