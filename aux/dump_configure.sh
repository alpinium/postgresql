#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

BASE_PATH=$(readlink --canonicalize "${BASH_SOURCE:-$0}")
BASE_DIRECTORY="${BASE_PATH%/*}"

OUTPUT_DIRECTORY="${BASE_DIRECTORY}/configure"

GH_SLUG='nginx/nginx'
VERSIONS=('12.22' '13.23' '14.25' '15.20' '16.16' '17.12' '18.7' '19.0')

TEMPORARY_FILES=()
function TrapExit()
{
    rm --recursive --force "${TEMPORARY_FILES[@]}"
}

trap TrapExit EXIT

for VERSION in "${VERSIONS[@]}"; do

    DOWNLOAD_URL="https://ftp.postgresql.org/pub/source/v${VERSION}/postgresql-${VERSION}.tar.gz"

    TEMPORARY_FILE="$(mktemp)"
    TEMPORARY_FILES+=("$TEMPORARY_FILE")
    TEMPORARY_DIRECTORY="$(mktemp --directory)"
    TEMPORARY_FILES+=("$TEMPORARY_DIRECTORY")

    curl --location --fail --silent --show-error --location --output "$TEMPORARY_FILE" --url "$DOWNLOAD_URL"

    tar --extract --gzip --file "$TEMPORARY_FILE" --directory "$TEMPORARY_DIRECTORY"
    SOURCE_DIRECTORY=$(find "$TEMPORARY_DIRECTORY" -mindepth 1 -maxdepth 1 -type d)

    mkdir --parents "${OUTPUT_DIRECTORY}/${VERSION}"
    OUTPUT_FILE="${OUTPUT_DIRECTORY}/${VERSION}/configure.txt"

    pushd "$SOURCE_DIRECTORY" &> /dev/null

    './configure' --help > "$OUTPUT_FILE"

    popd &> /dev/null

done
