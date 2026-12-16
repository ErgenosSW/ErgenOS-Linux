#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
lock="$root/installer-lock-minimal"

echo "Verifying installer dependency lock..."

(
    cd "$lock"
    sha256sum --strict -c SHA256SUMS

    LC_ALL=C pacman -Qp packages/*.pkg.tar.zst |
        LC_ALL=C sort |
        diff -u versions.lock -
)

echo "Installer dependency lock verified."

stage="$(mktemp -d "$root/installer-lock-minimal/build-XXXXXXXX")"
chmod 755 "$stage"

cp -a "$root/ergenos" "$stage/"
cp "$root/VERSION" "$stage/"
cp "$root/build.sh" "$stage/"
ln -s "$root/packages" "$stage/packages"

mkdir -p "$stage/repo"

cp "$lock"/packages/*.pkg.tar.zst "$stage/repo/"

# Use the locked Calamares binary.
sed -i '/^[[:space:]]*packages\/calamares$/d' \
    "$stage/build.sh"

# Include locked dependencies in the isolated ISO profile.
awk '{print $1}' "$lock/versions.lock" \
    >> "$stage/ergenos/packages.x86_64"

LC_ALL=C sort -u "$stage/ergenos/packages.x86_64" \
    -o "$stage/ergenos/packages.x86_64"

# Restore the original partition configuration.
sed -i \
    -e 's/defaultFileSystemType: "Btrfs"/defaultFileSystemType: "btrfs"/' \
    -e 's/\[ "Btrfs",/[ "btrfs",/' \
    "$stage/ergenos/airootfs/etc/calamares/modules/partition.conf"

echo "Isolated build directory: $stage"

export ERGENOS_OUTPUT_DIR="${ERGENOS_OUTPUT_DIR:-$root/out-1.4-minimal}"

cd "$stage"
exec bash ./build.sh "$@"
