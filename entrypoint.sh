#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

if [ "$#" -gt 0 ]; then
    exec "$@"
fi

if ! [[ ${POSTGRESQL_VERSION:-} =~ ^([0-9]+)\.[0-9]+$ ]]; then
    echo "Unexpected POSTGRESQL_VERSION: \"${POSTGRESQL_VERSION:-}\"" >&2
    exit 1
fi
POSTGRESQL_SHORT_VERSION="${BASH_REMATCH[1]}"

export PGDATA='/data/cluster'
POSTGRES_USER='postgres'
POSTGRES_GROUP='postgres'

RUN_AS=()
if [ "$(id --user)" -eq 0 ]; then
    RUN_AS=(setpriv --reuid="$POSTGRES_USER" --regid="$POSTGRES_GROUP" --init-groups --)
fi

if [ ! -d "$PGDATA" ] || [ ! -f "${PGDATA}/PG_VERSION" ]; then
    echo "Initializing PostgreSQL cluster in ${PGDATA}"

    if [ "${#RUN_AS[@]}" -gt 0 ]; then
        mkdir --parents "$PGDATA"
        chown "${POSTGRES_USER}:${POSTGRES_GROUP}" "$PGDATA"
        chmod 0700 "$PGDATA"
    fi

    if [ "$POSTGRESQL_SHORT_VERSION" -ge 17 ]; then
        LOCALE_OPTIONS=(--encoding='UTF8' --locale='C.UTF-8' --locale-provider='builtin' --builtin-locale='C.UTF-8')
    else
        LOCALE_OPTIONS=(--encoding='UTF8' --locale='C.UTF-8')
    fi

    "${RUN_AS[@]}" initdb \
        --pgdata="$PGDATA" \
        --username="$POSTGRES_USER" \
        "${LOCALE_OPTIONS[@]}" \
        --auth-local='peer' \
        --auth-host='scram-sha-256'

    cat > "${PGDATA}/pg_hba.conf" <<EOF
# TYPE  DATABASE        USER            ADDRESS                 METHOD
local   all             all                                     peer
local   replication     all                                     peer
host    all             all             all                     scram-sha-256
host    replication     all             all                     scram-sha-256
EOF

    # PostgreSQL 12 and 13 store md5 password hashes by default, which scram-sha-256 cannot verify
    cat >> "${PGDATA}/postgresql.conf" <<EOF
password_encryption = 'scram-sha-256'

# JIT compilation rarely pays off for short OLTP queries and its startup cost makes them slower
jit = off

# Logical decoding needs the most detailed WAL, full page images protect against torn pages after a crash
wal_level = logical
full_page_writes = on
EOF

    # PostgreSQL 15+ can compress WAL with zstd (built with --with-zstd), older versions only with pglz
    if [ "$POSTGRESQL_SHORT_VERSION" -ge 15 ]; then
        WAL_COMPRESSION='zstd'
    else
        WAL_COMPRESSION='on'
    fi
    cat >> "${PGDATA}/postgresql.conf" <<EOF
wal_compression = ${WAL_COMPRESSION}
EOF

fi

CLUSTER_VERSION=$(< "${PGDATA}/PG_VERSION")
if [ "$CLUSTER_VERSION" != "$POSTGRESQL_SHORT_VERSION" ]; then
    echo "Cluster in ${PGDATA} was created by PostgreSQL ${CLUSTER_VERSION}, this image runs PostgreSQL ${POSTGRESQL_VERSION}" >&2
    echo "Upgrade the cluster (e.g. pg_upgrade) or use an image with PostgreSQL ${CLUSTER_VERSION}" >&2
    exit 1
fi

CONTAINER_HELPER='/usr/local/lib/container-helper'
AUTOTUNE_FILE='autotune.conf'
MAX_CONNECTIONS=10

# Prints $1 limited to the range $2..$3
function Clamp()
{
    local VALUE="$1"
    if [ "$VALUE" -lt "$2" ]; then
        VALUE="$2"
    elif [ "$VALUE" -gt "$3" ]; then
        VALUE="$3"
    fi
    echo "$VALUE"
}

# Limits can change between starts (docker run --memory / --cpus), so the tuning is recomputed every time
if MEMORY_BYTES=$("$CONTAINER_HELPER" --memory-limit) && CPU_COUNT=$("$CONTAINER_HELPER" --cpu-limit) \
    && [[ $MEMORY_BYTES =~ ^[0-9]+$ ]] && [[ $CPU_COUNT =~ ^[0-9]+$ ]]; then

    MEMORY_KB=$(( MEMORY_BYTES / 1024 ))

    # Everything below is a memory budget that must fit into the container limit even when all
    # connections run heavy queries at once: the kernel OOM killer would otherwise kill a backend
    # and PostgreSQL would drop every connection while it recovers. Running slowly is preferred.

    # Kept free for the kernel, dirty page cache of temporary files waiting for the disk (counted
    # in the container limit) and allocations outside of the budget: 10 %, at least 32MB
    RESERVE_KB=$(( MEMORY_KB / 10 > 32768 ? MEMORY_KB / 10 : 32768 ))

    SHARED_BUFFERS_KB=$(Clamp $(( MEMORY_KB / 4 )) 128 $(( 64 * 1024 * 1024 )))
    EFFECTIVE_CACHE_SIZE_KB=$(( MEMORY_KB * 3 / 4 ))
    # 3 % of shared_buffers, between 32kB and 16MB, part of the shared memory
    WAL_BUFFERS_KB=$(Clamp $(( SHARED_BUFFERS_KB * 3 / 100 )) 32 16384)

    # Half of the CPUs for one query, at most 4; with a single CPU parallel query is disabled.
    # Reduced below when the memory is not enough for the workers.
    PARALLEL_PER_GATHER=$(Clamp $(( CPU_COUNT / 2 )) 0 4)
    if [ "$PARALLEL_PER_GATHER" -gt 0 ]; then
        MAX_PARALLEL_WORKERS="$CPU_COUNT"
    else
        MAX_PARALLEL_WORKERS=0
    fi
    MAX_WORKER_PROCESSES=$(( CPU_COUNT > 8 ? CPU_COUNT : 8 ))

    AUTOVACUUM_MAX_WORKERS=3
    MAINTENANCE_WORK_MEM_KB=$(Clamp $(( MEMORY_KB / 16 )) 1024 $(( 2 * 1024 * 1024 )))
    AUTOVACUUM_WORK_MEM_KB=$(Clamp $(( MEMORY_KB / 64 )) 1024 $(( 1024 * 1024 )))
    # Memory for decoding transactions in every logical replication sender (wal_level = logical)
    REPLICATION_SENDERS=2
    LOGICAL_DECODING_WORK_MEM_KB=$(Clamp $(( MEMORY_KB / 64 )) 64 $(( 64 * 1024 )))
    # Memory for temporary tables in every session
    TEMP_BUFFERS_KB=$(Clamp $(( MEMORY_KB / 256 )) 800 8192)

    # Private memory of every process (catalog caches, query plans, ...): measured about 2.3MB
    PROCESS_OVERHEAD_KB=3072

    # Every parallel worker is one more process running sorts and hashes: drop workers one by one
    # until the budget fits into the memory with work_mem of at least 4MB. With less, the buffers of
    # hash join batches add too much memory outside of work_mem (tested: 256MB without a CPU limit
    # ran out of memory with 2 workers), so small containers run without parallel query.
    MIN_PARALLEL_WORK_MEM_KB=4096
    while true; do
        # postmaster, checkpointer, background writer, WAL writer, autovacuum launcher, logical replication launcher
        PROCESSES=$(( 6 + MAX_CONNECTIONS + MAX_PARALLEL_WORKERS + AUTOVACUUM_MAX_WORKERS + REPLICATION_SENDERS ))

        FIXED_KB=$(( RESERVE_KB + SHARED_BUFFERS_KB + WAL_BUFFERS_KB \
            + PROCESSES * PROCESS_OVERHEAD_KB \
            + MAX_CONNECTIONS * TEMP_BUFFERS_KB \
            + MAINTENANCE_WORK_MEM_KB \
            + AUTOVACUUM_MAX_WORKERS * AUTOVACUUM_WORK_MEM_KB \
            + REPLICATION_SENDERS * LOGICAL_DECODING_WORK_MEM_KB ))

        # The rest is shared by all sorts and hashes: every connection and parallel worker may run
        # up to 4 of them at once (hash_mem_multiplier = 1 keeps hashes at work_mem as well)
        WORK_MEM_NODES=$(( (MAX_CONNECTIONS + MAX_PARALLEL_WORKERS) * 4 ))
        # At least 1MB: with less, a hash join splits into thousands of batches and their 8kB file
        # buffers take far more memory than work_mem itself (64kB: ~32MB for 2M rows, 1MB: ~2MB)
        WORK_MEM_KB=1024
        if [ "$MEMORY_KB" -gt "$FIXED_KB" ]; then
            WORK_MEM_KB=$(Clamp $(( (MEMORY_KB - FIXED_KB) / WORK_MEM_NODES )) 1024 $(( 1024 * 1024 )))
        fi

        if [ "$MAX_PARALLEL_WORKERS" -eq 0 ] || { [ "$WORK_MEM_KB" -ge "$MIN_PARALLEL_WORK_MEM_KB" ] \
            && [ $(( FIXED_KB + WORK_MEM_NODES * WORK_MEM_KB )) -le "$MEMORY_KB" ]; }; then
            break
        fi
        MAX_PARALLEL_WORKERS=$(( MAX_PARALLEL_WORKERS - 1 ))
        PARALLEL_PER_GATHER=$(Clamp "$PARALLEL_PER_GATHER" 0 "$MAX_PARALLEL_WORKERS")
    done

    if [ $(( FIXED_KB + WORK_MEM_NODES * WORK_MEM_KB )) -gt "$MEMORY_KB" ]; then
        echo "Warning: ${MEMORY_KB}kB of memory is not enough for ${MAX_CONNECTIONS} connections running heavy queries at once" >&2
    fi

    # A parallel hash join keeps its hash table in /dev/shm, which Docker limits to 64MB by default
    # (--shm-size). Only queries with parallel workers use it, every one with at least one worker
    # and its leader, up to 4 hashes each. When that does not fit, queries would fail with
    # "could not resize shared memory segment", so every worker builds its own hash in private memory.
    SHM_KB=$(df --block-size=1K --output=size /dev/shm 2> /dev/null | tail -n 1 | tr -d ' ' || true)
    SHM_NEEDED_KB=$(( MAX_PARALLEL_WORKERS * 2 * 4 * WORK_MEM_KB ))
    PARALLEL_HASH=''
    if [ "$MAX_PARALLEL_WORKERS" -gt 0 ] && { ! [[ $SHM_KB =~ ^[0-9]+$ ]] || [ "$SHM_NEEDED_KB" -gt "$SHM_KB" ]; }; then
        echo "/dev/shm (${SHM_KB:-unknown}kB) is too small for parallel hash joins, they are disabled; enable them with --shm-size=$(( SHM_NEEDED_KB / 1024 + 1 ))m"
        PARALLEL_HASH='enable_parallel_hash = off'
    fi

    # Both settings exist since PostgreSQL 13, PostgreSQL 12 sizes hashes by work_mem and decodes in fixed chunks
    HASH_MEM_MULTIPLIER=''
    LOGICAL_DECODING_WORK_MEM=''
    if [ "$POSTGRESQL_SHORT_VERSION" -ge 13 ]; then
        HASH_MEM_MULTIPLIER='hash_mem_multiplier = 1.0'
        LOGICAL_DECODING_WORK_MEM="logical_decoding_work_mem = ${LOGICAL_DECODING_WORK_MEM_KB}kB"
    fi

    echo "Tuning PostgreSQL for ${MEMORY_KB}kB of memory, ${CPU_COUNT} CPU(s) and ${MAX_CONNECTIONS} connections"

    cat > "${PGDATA}/${AUTOTUNE_FILE}" <<EOF
# Generated by entrypoint.sh on every start from the container's memory and CPU limits, do not edit.
# Override any value with ALTER SYSTEM (postgresql.auto.conf is read after this file).
# Memory: ${MEMORY_BYTES} bytes, CPUs: ${CPU_COUNT}

max_connections = ${MAX_CONNECTIONS}

shared_buffers = ${SHARED_BUFFERS_KB}kB
effective_cache_size = ${EFFECTIVE_CACHE_SIZE_KB}kB
wal_buffers = ${WAL_BUFFERS_KB}kB
work_mem = ${WORK_MEM_KB}kB
${HASH_MEM_MULTIPLIER}
temp_buffers = ${TEMP_BUFFERS_KB}kB
maintenance_work_mem = ${MAINTENANCE_WORK_MEM_KB}kB
autovacuum_max_workers = ${AUTOVACUUM_MAX_WORKERS}
autovacuum_work_mem = ${AUTOVACUUM_WORK_MEM_KB}kB
${LOGICAL_DECODING_WORK_MEM}

max_worker_processes = ${MAX_WORKER_PROCESSES}
max_parallel_workers = ${MAX_PARALLEL_WORKERS}
max_parallel_workers_per_gather = ${PARALLEL_PER_GATHER}
max_parallel_maintenance_workers = ${PARALLEL_PER_GATHER}
${PARALLEL_HASH}
EOF
else
    echo "Cannot detect memory and CPU limits, PostgreSQL runs without tuning" >&2
    : > "${PGDATA}/${AUTOTUNE_FILE}"
fi

if [ "${#RUN_AS[@]}" -gt 0 ]; then
    chown "${POSTGRES_USER}:${POSTGRES_GROUP}" "${PGDATA}/${AUTOTUNE_FILE}"
fi

# Appended once, also to clusters created before autotuning existed; being last, it overrides earlier settings
if ! grep --quiet --fixed-strings --line-regexp "include_if_exists = '${AUTOTUNE_FILE}'" "${PGDATA}/postgresql.conf"; then
    echo "include_if_exists = '${AUTOTUNE_FILE}'" >> "${PGDATA}/postgresql.conf"
fi

# When memory runs out, the kernel should kill a backend rather than the postmaster: PostgreSQL then
# recovers by itself, a killed postmaster stops the container. Raising the score needs no privileges.
export PG_OOM_ADJUST_FILE='/proc/self/oom_score_adj'
export PG_OOM_ADJUST_VALUE='500'

exec "${RUN_AS[@]}" postgres \
    -D "$PGDATA" \
    --listen_addresses='*'
