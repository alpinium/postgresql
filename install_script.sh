#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

BASE_PATH=$(readlink --canonicalize "${BASH_SOURCE:-$0}")
BASE_DIRECTORY="${BASE_PATH%/*}"

export DEBIAN_FRONTEND="noninteractive"

cat > '/etc/apt/preferences.d/no-debian-postgresql' <<EOF
Package: postgresql* libpq*
Pin: release *
Pin-Priority: -1
EOF

source "${BASE_DIRECTORY}/variables.sh"

apt-get update --assume-yes
apt-get dist-upgrade --assume-yes
apt-get install --assume-yes --no-install-recommends ca-certificates "${DEBIAN_PACKAGES[@]}"

ldconfig

POSTGRES_HOME='/var/lib/postgresql'
groupadd --system --gid 999 postgres
useradd --system --uid 999 --gid postgres --home-dir "$POSTGRES_HOME" --shell /bin/bash --no-create-home postgres

install --directory --owner=postgres --group=postgres --mode=0755 "$POSTGRES_HOME"
install --directory --owner=postgres --group=postgres --mode=0700 "${POSTGRES_HOME}/data"
install --directory --owner=postgres --group=postgres --mode=2775 /run/postgresql

rm --recursive --force /var/cache/apt/*.bin /var/cache/apt/archives/*.deb /var/cache/apt/archives/partial/* /var/lib/apt/lists/* /tmp/* 2>/dev/null || true
