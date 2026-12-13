ARG DEBIAN_CODENAME=""
ARG POSTGRESQL_VERSION=""

FROM debian:${DEBIAN_CODENAME}-slim AS build

ARG DEBIAN_CODENAME
ENV DEBIAN_CODENAME=${DEBIAN_CODENAME}
ARG POSTGRESQL_VERSION
ENV POSTGRESQL_VERSION=${POSTGRESQL_VERSION}

RUN --mount=type=bind,source=build_script.sh,target=/mnt/docker/build_script.sh \
    --mount=type=bind,source=configuration.yaml,target=/mnt/docker/configuration.yaml \
    bash /mnt/docker/build_script.sh

FROM debian:${DEBIAN_CODENAME}-slim

ARG DEBIAN_CODENAME
ENV DEBIAN_CODENAME=${DEBIAN_CODENAME}
ARG POSTGRESQL_VERSION
ENV POSTGRESQL_VERSION=${POSTGRESQL_VERSION}

COPY --from=build /output/ /

RUN --mount=type=bind,from=build,source=/mnt/docker/variables.sh,target=/mnt/docker/variables.sh \
    --mount=type=bind,source=install_script.sh,target=/mnt/docker/install_script.sh \
    bash /mnt/docker/install_script.sh

ARG TARGETARCH
ARG CONTAINER_HELPER_VERSION="1.0.0"
ADD --chmod=0755 \
    https://github.com/alpinium/container-helper/releases/download/v${CONTAINER_HELPER_VERSION}/container-helper-linux-${TARGETARCH} \
    /usr/local/lib/container-helper

COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh

VOLUME /data

EXPOSE 5432

SHELL ["/bin/bash", "-c"]

# SIGINT is PostgreSQL's fast shutdown, SIGQUIT would be an immediate shutdown followed by crash recovery
STOPSIGNAL SIGINT

# Without arguments the entrypoint initializes /data/cluster if needed and starts the server,
# any arguments are executed instead
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
