#!/bin/bash

# Builds images locally the same way as .github/workflows/build.yml,
# runs the smoke test and keeps the result in the local Docker image store.
# Nothing is pushed anywhere.
#
# Usage: ./debug_script.sh [POSTGRESQL] [DEBIAN] [PLATFORM]
#   POSTGRESQL - PostgreSQL major version from configuration.yaml (e.g. 18), default: all
#   DEBIAN     - Debian codename (e.g. trixie), default: all
#   PLATFORM   - target platform (e.g. linux/arm64), default: native platform
#
# Examples:
#   ./debug_script.sh                       # all combinations, native platform
#   ./debug_script.sh 18                    # PostgreSQL 18 on all Debian releases
#   ./debug_script.sh 18 trixie linux/arm64

set -euo pipefail
IFS=$'\n\t'

BASE_PATH=$(readlink --canonicalize "${BASH_SOURCE:-$0}")
BASE_DIRECTORY="${BASE_PATH%/*}"

FILTER_POSTGRESQL="${1:-}"
FILTER_DEBIAN="${2:-}"
PLATFORM="${3:-}"
IMAGE="postgresql-debug"

# How long the server may take to initialize the cluster and start accepting connections
STARTUP_TIMEOUT=120

for COMMAND in docker yq jq; do
    if ! command -v "$COMMAND" > /dev/null; then
        echo "Missing required command: ${COMMAND}"
        exit 1
    fi
done

CONFIG=$(yq -o=json "${BASE_DIRECTORY}/configuration.yaml")

TARGETS=$(echo "$CONFIG" | jq -r --arg postgresql "$FILTER_POSTGRESQL" --arg debian "$FILTER_DEBIAN" '
    .postgresql_versions | to_entries[]
    | select($postgresql == "" or .key == $postgresql)
    | .key as $MAJOR
    | .value.postgresql.version as $VERSION
    | .value.debian[]
    | select($debian == "" or . == $debian)
    | [$MAJOR, $VERSION, .] | @tsv')

if [ -z "$TARGETS" ]; then
    echo "No PostgreSQL × Debian combination matches POSTGRESQL='${FILTER_POSTGRESQL}' DEBIAN='${FILTER_DEBIAN}'"
    exit 1
fi

PLATFORM_ARGS=()
if [ -n "$PLATFORM" ]; then
    PLATFORM_ARGS=(--platform "$PLATFORM")
fi

# Same label values as in CI, the commit is marked "-dirty" when there are uncommitted changes
VCS_REF=$(git -C "$BASE_DIRECTORY" describe --always --dirty --abbrev=40 --match='' 2>/dev/null || true)
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# The server smoke test runs in a throwaway container with its own volume
CONTAINER="postgresql-debug-$$"
function RemoveContainer()
{
    docker rm --force --volumes "$CONTAINER" &> /dev/null || true
}
trap RemoveContainer EXIT

# Runs a command in the server container as the postgres user
function ServerExec()
{
    docker exec --user postgres "$CONTAINER" "$@"
}

FAILED=()
SUCCEEDED=()
while read -r -u 3 MAJOR VERSION DEBIAN; do
    TAG="${IMAGE}:${VERSION}-${DEBIAN}"

    echo "###########"
    echo "POSTGRESQL_VERSION: ${VERSION}"
    echo "DEBIAN_CODENAME: ${DEBIAN}"
    echo "PLATFORM: ${PLATFORM:-native}"
    echo "IMAGE: ${TAG}"
    echo "###########"

    # The point release is read from the base image
    if ! DEBIAN_POINT_RELEASE=$(docker run --rm --pull always "${PLATFORM_ARGS[@]}" "debian:${DEBIAN}-slim" cat /etc/debian_version); then
        FAILED+=("${TAG} (Debian release)")
        continue
    fi
    echo "DEBIAN_POINT_RELEASE: ${DEBIAN_POINT_RELEASE}"

    if ! LABELS=$(POSTGRESQL_VERSION="$VERSION" POSTGRESQL_MAJOR="$MAJOR" DEBIAN_CODENAME="$DEBIAN" \
        DEBIAN_POINT_RELEASE="$DEBIAN_POINT_RELEASE" VCS_REF="$VCS_REF" BUILD_DATE="$BUILD_DATE" \
        bash "${BASE_DIRECTORY}/labels_script.sh"); then
        FAILED+=("${TAG} (labels)")
        continue
    fi
    LABEL_ARGS=()
    while read -r LABEL; do
        LABEL_ARGS+=(--label "$LABEL")
    done <<< "$LABELS"

    if ! docker buildx build \
        --load \
        "${PLATFORM_ARGS[@]}" \
        --build-arg "DEBIAN_CODENAME=${DEBIAN}" \
        --build-arg "POSTGRESQL_VERSION=${VERSION}" \
        "${LABEL_ARGS[@]}" \
        --tag "$TAG" \
        "$BASE_DIRECTORY"; then
        FAILED+=("${TAG} (build)")
        continue
    fi

    # set -e is ignored inside "if", so every test is checked explicitly
    SMOKE_FAILED=()

    # Commands passed to the image are executed by the entrypoint instead of the server
    SMOKE_TESTS=(
        "postgres --version"
        "test \"\$(postgres --version)\" = \"postgres (PostgreSQL) ${VERSION}\""
        "test \"\$(pg_config --version)\" = \"PostgreSQL ${VERSION}\""
        "grep -q VERSION_CODENAME=${DEBIAN} /etc/os-release"
        "id postgres"
    )
    for SMOKE_TEST in "${SMOKE_TESTS[@]}"; do
        echo "+ ${SMOKE_TEST}"
        if ! docker run --rm "${PLATFORM_ARGS[@]}" "$TAG" sh -c "$SMOKE_TEST"; then
            SMOKE_FAILED+=("$SMOKE_TEST")
        fi
    done

    # Without arguments the entrypoint initializes /data/cluster and starts the server,
    # tuned for the container limits (shared_buffers is a quarter of the memory)
    RemoveContainer
    echo "+ server start"
    if ! docker run --detach --name "$CONTAINER" --memory=512m --cpus=2 "${PLATFORM_ARGS[@]}" "$TAG" > /dev/null; then
        SMOKE_FAILED+=("server start")
    else
        READY=''
        for (( SECOND = 0; SECOND < STARTUP_TIMEOUT; SECOND++ )); do
            if ServerExec pg_isready --quiet; then
                READY='yes'
                break
            fi
            if [ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER")" != 'true' ]; then
                break
            fi
            sleep 1
        done

        if [ -z "$READY" ]; then
            docker logs "$CONTAINER" || true
            SMOKE_FAILED+=("server start")
        else
            # PostgreSQL 15+ compresses WAL with zstd, older versions with pglz (entrypoint.sh)
            WAL_COMPRESSION='on'
            if [ "$MAJOR" -ge 15 ]; then
                WAL_COMPRESSION='zstd'
            fi
            SERVER_TESTS=(
                "test \"\$(cat /data/cluster/PG_VERSION)\" = \"${MAJOR}\""
                "psql --no-align --tuples-only --command='select version()'"
                "psql --quiet --command='create extension pgcrypto' --command='create extension plperl' --command='create extension plpython3u' --command='create extension pltcl'"
                "test \"\$(psql --no-align --tuples-only --command='select pg_encoding_to_char(encoding) from pg_database where datname = current_database()')\" = UTF8"
                "test \"\$(psql --no-align --tuples-only --command='show jit')\" = off"
                "test \"\$(psql --quiet --no-align --tuples-only --command='set jit = on' --command='select pg_jit_available()')\" = t"
                "test \"\$(psql --no-align --tuples-only --command='show max_connections')\" = 10"
                "test \"\$(psql --no-align --tuples-only --command='show shared_buffers')\" = 128MB"
                "test \"\$(psql --no-align --tuples-only --command='show wal_level')\" = logical"
                "test \"\$(psql --no-align --tuples-only --command='show wal_compression')\" = ${WAL_COMPRESSION}"
                "psql --quiet --command=\"alter user postgres password 'debug'\""
                "PGPASSWORD=debug psql --host=127.0.0.1 --no-align --tuples-only --command='select 1'"
                "! PGPASSWORD=wrong psql --host=127.0.0.1 --command='select 1' 2> /dev/null"
            )
            for SERVER_TEST in "${SERVER_TESTS[@]}"; do
                echo "+ ${SERVER_TEST}"
                if ! ServerExec sh -c "$SERVER_TEST"; then
                    SMOKE_FAILED+=("$SERVER_TEST")
                fi
            done

            # STOPSIGNAL SIGINT makes a fast shutdown, the server exits cleanly with 0
            echo "+ server stop"
            if ! docker stop "$CONTAINER" > /dev/null \
                || [ "$(docker inspect --format '{{.State.ExitCode}}' "$CONTAINER")" != '0' ]; then
                docker logs "$CONTAINER" || true
                SMOKE_FAILED+=("server stop")
            fi
        fi
    fi
    RemoveContainer

    if [ "${#SMOKE_FAILED[@]}" -gt 0 ]; then
        for SMOKE_TEST in "${SMOKE_FAILED[@]}"; do
            FAILED+=("${TAG} (smoke test: ${SMOKE_TEST})")
        done
        continue
    fi

    SUCCEEDED+=("$TAG")
done 3<<< "$TARGETS"

echo "###########"
for TAG in "${SUCCEEDED[@]}"; do
    echo "OK:     ${TAG}"
done
for TAG in "${FAILED[@]}"; do
    echo "FAILED: ${TAG}"
done

if [ "${#FAILED[@]}" -gt 0 ]; then
    exit 1
fi
