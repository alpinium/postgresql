#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

BASE_PATH=$(readlink --canonicalize "${BASH_SOURCE:-$0}")
BASE_DIRECTORY="${BASE_PATH%/*}"

source '/etc/os-release'
DEBIAN_CODENAME="$VERSION_CODENAME"
export DEBIAN_FRONTEND="noninteractive"

MACHINE_ARCHITECTURE="$(uname -m)"
CPU_LIMIT="$(nproc)"
DEBIAN_ARCHITECTURE="$(dpkg --print-architecture)"

case "$DEBIAN_ARCHITECTURE" in
    'amd64')
        GNU_ARCH='x86_64-linux-gnu'
        DEB_MULTI_ARCH='x86_64-linux-gnu'
        MARCH='x86-64-v2'
        ;;
    'arm64')
        GNU_ARCH='aarch64-linux-gnu'
        DEB_MULTI_ARCH='aarch64-linux-gnu'
        MARCH='armv8.2-a'
        ;;
    *) echo "Unknown architecture ${DEBIAN_ARCHITECTURE}" >&2
       exit 1
       ;;
esac

export GNU_ARCH
export DEB_MULTI_ARCH

if ! [[ ${POSTGRESQL_VERSION:-} =~ ^([0-9]+)\.[0-9]+$ ]]; then
    echo "Unexpected POSTGRESQL_VERSION: \"${POSTGRESQL_VERSION:-}\"" >&2
    exit 1
fi

POSTGRESQL_SHORT_VERSION="${BASH_REMATCH[1]}"

CPU_LIMIT="$(nproc)"
QUOTA='' PERIOD=''
IFS=' ' read -r QUOTA PERIOD < '/sys/fs/cgroup/cpu.max' 2>/dev/null || true
case "$QUOTA" in
    ''|'max')
        ;;
    *)
        LIMIT=$(( (QUOTA + PERIOD - 1) / PERIOD ))
        if [ "$LIMIT" -lt "$CPU_LIMIT" ]; then
            CPU_LIMIT="$LIMIT"
        fi
        ;;
esac

MEM_LIMIT=''
IFS=' ' read -r MEM_LIMIT < '/sys/fs/cgroup/memory.max' 2>/dev/null || true
case "$MEM_LIMIT" in
    ''|'max')
        MEM_LIMIT=$(( $(getconf _PHYS_PAGES) * $(getconf PAGESIZE) ))
        ;;
esac

apt-get update --assume-yes
apt-get dist-upgrade --assume-yes
apt-get install --assume-yes --no-install-recommends yq

OPTIONS=()
DEBIAN_PACKAGES=()
DEBIAN_DEV_PACKAGES=()
while read -r EXTENSION; do
    EXTENSION_OPTIONS=$(yq -r --arg extension "$EXTENSION" '.extensions[$extension].options // [] | @tsv' "${BASE_DIRECTORY}/configuration.yaml")
    OPTIONS+=($EXTENSION_OPTIONS)

    EXTENSION_DEBIAN_OPTIONS=$(yq -r --arg extension "$EXTENSION" --arg debian "$DEBIAN_CODENAME" '.extensions[$extension].debian[$debian].options // [] | @tsv' "${BASE_DIRECTORY}/configuration.yaml")
    OPTIONS+=($EXTENSION_DEBIAN_OPTIONS)

    EXTENSION_DEBIAN_PACKAGES=$(yq -r --arg extension "$EXTENSION" --arg debian "$DEBIAN_CODENAME" '.extensions[$extension].debian[$debian].packages // [] | @tsv' "${BASE_DIRECTORY}/configuration.yaml")
    DEBIAN_PACKAGES+=($EXTENSION_DEBIAN_PACKAGES)

    EXTENSION_DEBIAN_DEV_PACKAGES=$(yq -r --arg extension "$EXTENSION" --arg debian "$DEBIAN_CODENAME" '.extensions[$extension].debian[$debian].dev_packages // [] | @tsv' "${BASE_DIRECTORY}/configuration.yaml")
    DEBIAN_DEV_PACKAGES+=($EXTENSION_DEBIAN_DEV_PACKAGES)
    
done < <(yq -r --arg ver "$POSTGRESQL_SHORT_VERSION" '.postgresql_versions[$ver].extensions[]' "${BASE_DIRECTORY}/configuration.yaml")

echo "###########"
echo "MACHINE_ARCHITECTURE: ${MACHINE_ARCHITECTURE}"
echo "###########"
echo "CPU_LIMIT: ${CPU_LIMIT}"
echo "###########"
echo "MEMORY_LIMIT: $(( MEM_LIMIT / 1024 / 1024 )) MiB"
echo "###########"
echo "DEBIAN_ARCHITECTURE: ${DEBIAN_ARCHITECTURE}"
echo "###########"
echo "DEBIAN_CODENAME: ${DEBIAN_CODENAME}"
echo "###########"
echo "POSTGRESQL_VERSION: ${POSTGRESQL_VERSION}"
echo "###########"
echo "POSTGRESQL_SHORT_VERSION: ${POSTGRESQL_SHORT_VERSION}"
echo "###########"
echo "OPTIONS: ${OPTIONS[@]}"
echo "###########"
echo "DEBIAN_PACKAGES: ${DEBIAN_PACKAGES[@]}"
echo "###########"
echo "DEBIAN_DEV_PACKAGES: ${DEBIAN_DEV_PACKAGES[@]}"
echo "###########"

BUILD_PACKAGES=('bison' 'build-essential' 'flex' 'perl' 'pkg-config')

apt-get install --assume-yes --no-install-recommends ca-certificates curl gzip tar "${BUILD_PACKAGES[@]}" "${DEBIAN_DEV_PACKAGES[@]}"

POSTGRESQL_URL="https://ftp.postgresql.org/pub/source/v${POSTGRESQL_VERSION}/postgresql-${POSTGRESQL_VERSION}.tar.gz"

POSTGRESQL_SOURCE_PATH=$(mktemp)
POSTGRESQL_SOURCE_DIRECTORY=$(mktemp --directory)

curl --fail --location --show-error --silent --output "$POSTGRESQL_SOURCE_PATH" "$POSTGRESQL_URL"
tar --gzip --extract --file "$POSTGRESQL_SOURCE_PATH" -C "$POSTGRESQL_SOURCE_DIRECTORY" --strip-components=1

OUTPUT_DIRECTORY='/output'
PREFIX='/usr/local'
SYSCONF_DIRECTORY='/etc/postgresql'
CONFIG_VARIABLES='/mnt/docker/variables.sh'

mkdir --parents "$OUTPUT_DIRECTORY" "${CONFIG_VARIABLES%/*}"
declare -p DEBIAN_PACKAGES > "$CONFIG_VARIABLES"

pushd "$POSTGRESQL_SOURCE_DIRECTORY" &> /dev/null

export CFLAGS="-g -O2 -march=${MARCH} -mtune=generic -fstack-protector-strong -fno-omit-frame-pointer"
export CXXFLAGS="$CFLAGS"
export CPPFLAGS='-D_FORTIFY_SOURCE=2'
export LDFLAGS='-Wl,-O1 -Wl,-z,relro -Wl,-z,now'
export MAKEFLAGS="-j${CPU_LIMIT}"

./configure \
    --build="$GNU_ARCH" \
    --prefix="$PREFIX" \
    --sysconfdir="$SYSCONF_DIRECTORY" \
    "${OPTIONS[@]}"

make
make --directory=contrib

make install DESTDIR="$OUTPUT_DIRECTORY"
make --directory=contrib install DESTDIR="$OUTPUT_DIRECTORY"

popd &> /dev/null

rm --recursive --force /tmp/* 2>/dev/null || true
