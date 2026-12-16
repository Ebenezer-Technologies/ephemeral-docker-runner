# Must match the host runner's release: the e2e preflight
# (tools/test/lib/e2e_lifecycle.sh) refuses anything other than Ubuntu 26.
FROM ubuntu:26.04

ENV DEBIAN_FRONTEND=noninteractive
ENV RUNNER_MANUALLY_TRAP_SIG=1
ENV ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1

# Dependencias básicas del sistema, git, python, node y docker cli.
# docker-buildx and docker-compose-v2 provide `docker buildx build` and
# `docker compose`, which the e2e scripts call. nodejs matches the host runner's
# major version (22); workflows that need another one still use setup-node.
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    ca-certificates \
    git \
    jq \
    tar \
    gzip \
    libicu78 \
    libssl3t64 \
    tzdata \
    iptables \
    iproute2 \
    procps \
    python3 \
    python3-pip \
    sudo \
    docker.io \
    docker-buildx \
    docker-compose-v2 \
    nodejs \
    npm \
    && rm -rf /var/lib/apt/lists/*

# Instalar .NET 8 SDK nativo
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh | bash -s -- --channel 8.0 --install-dir /usr/share/dotnet \
    && ln -s /usr/share/dotnet/dotnet /usr/bin/dotnet

# Crear usuario runner no-root con sudo
RUN useradd -m -s /bin/bash runner \
    && usermod -aG sudo runner \
    && echo "runner ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

WORKDIR /opt/actions-runner

# Usar el archivo del runner ya descargado en el host
COPY actions-runner-linux-x64-2.338.0.tar.gz .
RUN tar xzf actions-runner-linux-x64-2.338.0.tar.gz && rm actions-runner-linux-x64-2.338.0.tar.gz \
    && ./bin/installdependencies.sh \
    && chown -R runner:runner /opt/actions-runner

# /actions-runner is the runner work root. In `dind` mode each worker owns its own
# container filesystem, so the path is private and identical everywhere -- which is
# what the compiled test assemblies embed.
RUN mkdir -p /actions-runner && chown runner:runner /actions-runner

# Docker-in-Docker needs its own storage root so nested images do not land on the
# outer container's overlay filesystem (overlay-on-overlay is not usable).
RUN mkdir -p /var/lib/docker && chown runner:runner /var/lib/docker

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Entrypoint starts as root in `dind` mode (dockerd requires it) and drops to the
# runner user for host-socket mode.
ENTRYPOINT ["/entrypoint.sh"]
