# Custom GitHub Actions Runner with Build Tools
# Based on summerwind/actions-runner (NOT -dind) with all tools from library/base

# PIN THE BASE. This was `:latest`, which meant the runner binary baked into our image was
# whatever the base happened to ship on the day someone last rebuilt — invisible from the
# Dockerfile and drifting silently from what GitHub requires.
#
# That bit us on 2026-08-17: the image carried actions/runner 2.332.0 while GitHub had moved to
# 2.336.0, so every FRESH ephemeral runner pod self-updated on its first job pickup and the job it
# was picking up died at "Set up job". Roughly every other CI run failed, for days, with a failure
# that looks like a code problem and isn't.
#
# Keep this pinned to an explicit version+OS. Bumping it is then a one-line, reviewable change with
# a visible blast radius, and the OS can't shift under the toolchain layers below (which assume
# Ubuntu 24.04 / apt + lsb_release). Check https://hub.docker.com/r/summerwind/actions-runner/tags
# when GitHub starts requiring a newer runner; the tell is "Runner update in progress" in pod logs.
#
# NOT the -dind variant. ARC runs the Docker daemon in the `docker` sidecar it injects
# (RunnerDeployment `dockerEnabled: true`); the runner container only needs the docker CLI. The
# -dind image's entrypoint ALSO starts `sudo dockerd` in the runner container. Both containers
# share the pod's /run emptyDir; the runner's copy dies on iptables ~1s after boot and its cleanup
# unlinks /run/docker/containerd/containerd.sock -- the sidecar's LIVE socket. Builds then work
# only while buildkit reuses an already-open connection; the first re-dial (~30 min idle) fails
# forever with "dial unix:///var/run/docker/containerd/containerd.sock: timeout" and `docker info`
# (riding dockerd's old connection) keeps the liveness probe green. Found on prod 2026-10-09.
FROM summerwind/actions-runner:v2.336.0-ubuntu-24.04@sha256:ac52790f2737b2ef1be90a6708280cf2f0b2cf838f421ee7cce42d7511951976

USER root

# The build keeps a layer cache between runs, so without a change here the apt layers below are
# reused and a rebuild ships the OS packages of the previous one. Set this to the day of the
# rebuild to fetch current packages.
ARG OS_PACKAGES_DATE=2026-12-16

# Install base dependencies
RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    curl \
    git \
    unzip \
    jq \
    ca-certificates \
    gnupg \
    lsb-release \
    protobuf-compiler \
    build-essential \
    cmake \
    clang \
    pkg-config \
    libssl-dev \
    libatomic1 \
    && rm -rf /var/lib/apt/lists/*

# Summerwind has no 2.338.x tag yet. Replace the runner payload while preserving
# ARC's startup scripts and hooks; ARC moves externalstmp into place at startup.
# Keep this at GitHub's latest release (gh api /repos/actions/runner/releases/latest): a pod whose
# runner is behind self-updates before its first job, a ~700 MB download and unpack on EVERY
# ephemeral pod (measured on prod 2026-11-15 with 2.338.0 against 2.338.2: 150 pods a day).
ARG ACTIONS_RUNNER_VERSION=2.339.1
ARG ACTIONS_RUNNER_SHA256=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f
RUN test "$(dpkg --print-architecture)" = amd64 \
    && curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 "https://github.com/actions/runner/releases/download/v${ACTIONS_RUNNER_VERSION}/actions-runner-linux-x64-${ACTIONS_RUNNER_VERSION}.tar.gz" -o /tmp/runner.tgz \
    && echo "${ACTIONS_RUNNER_SHA256}  /tmp/runner.tgz" | sha256sum -c - \
    && rm -rf /runnertmp/bin /runnertmp/externalstmp \
    && tar xzf /tmp/runner.tgz -C /runnertmp \
    && mv /runnertmp/externals /runnertmp/externalstmp \
    && rm /tmp/runner.tgz \
    && test "$(/runnertmp/bin/Runner.Listener --version)" = "${ACTIONS_RUNNER_VERSION}"

# Version variables (matching builder image)
ENV SCALA3_VERSION=3.9.0
ENV SBT_VERSION=1.13.1
ENV YARN_VERSION=1.22.22
ENV PNPM_VERSION=11.28.11
ENV PATH="/usr/local/sbt/bin:$PATH"

# Use bash for parameter expansion
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Install Temurin JDK 25
RUN curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public | apt-key add - \
    && echo "deb https://packages.adoptium.net/artifactory/deb $(lsb_release -cs) main" | tee /etc/apt/sources.list.d/adoptium.list \
    && apt-get update \
    && apt-get install -y temurin-25-jdk \
    && rm -rf /var/lib/apt/lists/*

ENV JAVA_HOME=/usr/lib/jvm/temurin-25-jdk-amd64
ENV PATH="${JAVA_HOME}/bin:${PATH}"

# Install Node.js 26 (LTS "Lithium", Active LTS since 2026-10-28, supported to 2029-04) from the
# official tarball, pinned.
# NodeSource's setup_NN.x installed whatever was current on the rebuild day and lagged upstream
# security releases (22.23.4, 2026-10-21, was missing there when it shipped).
# (Node 20 is EOL; the actions themselves run on their own bundled node24.)
ARG NODE_VERSION=26.15.1
ARG NODE_SHA256=1866b4e5a0116e006cdffd40c32980429760613406df18fa5e8900efd0a662cd
RUN curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.gz" -o /tmp/node.tgz \
    && echo "${NODE_SHA256}  /tmp/node.tgz" | sha256sum -c - \
    && tar xzf /tmp/node.tgz -C /usr/local --strip-components=1 --no-same-owner \
    && rm /tmp/node.tgz \
    && test "$(node -v)" = "v${NODE_VERSION}" \
    && npm install --global npm@11

# Playwright: pin version and pre-install Chromium binary + OS deps into the image.
# The baked Chromium must match the apps' @playwright/test (teob-feeds pins it exactly and its ui-e2e workflow
# runs on this image's Node). Bump here and in those apps together.
# Not below 1.60.0 while the image is on Node 24.16+ or 26: the browser installer of older versions unpacks
# Chromium and never returns (microsoft/playwright#41133; the image build hung on 1.58.2 on 2026-11-15).
ENV PLAYWRIGHT_VERSION=1.66.1
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-browsers
RUN npm install --global @playwright/test@${PLAYWRIGHT_VERSION} \
    && npx playwright install-deps chromium \
    && mkdir -p "$PLAYWRIGHT_BROWSERS_PATH" \
    && timeout 900 npx playwright install chromium \
    && test -d "$PLAYWRIGHT_BROWSERS_PATH"/chromium_headless_shell-* \
    && chmod -R 777 "$PLAYWRIGHT_BROWSERS_PATH"

# Install Yarn and PNPM
RUN npm install --global yarn@${YARN_VERSION} pnpm@${PNPM_VERSION} \
    && pnpm config set store-dir .pnpm-store

# Pin Rust independently of the image rebuild date. Repositories may override it
# with rust-toolchain.toml; wsgrpc builds inside its own pinned Debian builder.
ENV RUST_VERSION=1.100.1
ARG CARGO_AUDIT_VERSION=0.22.2
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "${RUST_VERSION}" \
    && rustup component add --toolchain "${RUST_VERSION}" rustfmt clippy \
    && cargo install cargo-audit --version "${CARGO_AUDIT_VERSION}" --locked

# Install Scala (using GitHub releases like builder image)
ARG SCALA3_SHA256=0815d7aa2838fc5c806d3f228ad6e1f6a4421f57fa5407dad3698b91b94b3ec0
RUN mkdir -p /usr/share/scala \
    && curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 "https://github.com/scala/scala3/releases/download/${SCALA3_VERSION}/scala3-${SCALA3_VERSION}-x86_64-pc-linux.tar.gz" -o /tmp/scala.tgz \
    && echo "${SCALA3_SHA256}  /tmp/scala.tgz" | sha256sum -c - \
    && tar xzf /tmp/scala.tgz -C /usr/share/scala --strip-components=1 \
    && rm /tmp/scala.tgz \
    && ln -s /usr/share/scala/bin/* /usr/local/bin/

# Install SBT (using GitHub releases like builder image)
ARG SBT_SHA256=4a20e36c1642b6d5be34ef641d2ed6c8c0d464e6145283730d5566716e4083be
RUN mkdir -p "/usr/local/sbt" \
    && curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 "https://github.com/sbt/sbt/releases/download/v${SBT_VERSION}/sbt-${SBT_VERSION}.tgz" -o /tmp/sbt.tgz \
    && echo "${SBT_SHA256}  /tmp/sbt.tgz" | sha256sum -c - \
    && tar xzf /tmp/sbt.tgz -C /usr/local/sbt --strip-components=1 --exclude=bin/sbtn-x86_64-pc-win32.exe --exclude=bin/sbtn-x86_64-apple-darwin \
    && rm /tmp/sbt.tgz \
    && sbt --allow-empty -Dsbt.rootdir=true sbtVersion

# Warm up SBT cache with Scala 3
RUN mkdir -p /tmp/sbt-warmup/project \
    && cd /tmp/sbt-warmup \
    && echo "scalaVersion := \"${SCALA3_VERSION}\"" > build.sbt \
    && echo "sbt.version=${SBT_VERSION}" > project/build.properties \
    && echo "--enable-native-access=ALL-UNNAMED" > .jvmopts \
    && echo "case object Temp" > Temp.scala \
    && mkdir -p "/root/.sbt/1.0/plugins" \
    && sbt compile \
    && cd / \
    && rm -rf /tmp/sbt-warmup \
    && rm -rf /tmp/.sbt && mkdir -p /tmp/.sbt && chmod 1777 /tmp/.sbt

# Install Helm (the deploy workflows lint/package charts and push them as OCI)
ARG HELM_VERSION=v3.22.2
ARG HELM_SHA256=ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd
RUN curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" -o /tmp/helm.tgz \
    && echo "${HELM_SHA256}  /tmp/helm.tgz" | sha256sum -c - \
    && tar -xzf /tmp/helm.tgz -C /tmp \
    && mv /tmp/linux-amd64/helm /usr/local/bin/helm \
    && chmod +x /usr/local/bin/helm \
    && rm -rf /tmp/helm.tgz /tmp/linux-amd64

# Install yq
ARG YQ_VERSION=v4.55.1
ARG YQ_SHA256=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
RUN curl -fsSL "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" -o /usr/local/bin/yq \
    && echo "${YQ_SHA256}  /usr/local/bin/yq" | sha256sum -c - \
    && chmod +x /usr/local/bin/yq

# Install the GitHub CLI. Workflows call `gh api` / `gh release create`; GitHub-hosted runners ship it,
# this image did not, so those steps died with "gh: command not found" once jobs moved to our own runners.
ARG GH_CLI_VERSION=2.108.0
ARG GH_CLI_SHA256=09e70fd99387e52be0194131aafbac111d3404970ccc0a936f77654bba5f691e
RUN curl -fsSL --retry 5 --retry-all-errors --connect-timeout 20 --max-time 300 "https://github.com/cli/cli/releases/download/v${GH_CLI_VERSION}/gh_${GH_CLI_VERSION}_linux_amd64.tar.gz" -o /tmp/gh.tgz \
    && echo "${GH_CLI_SHA256}  /tmp/gh.tgz" | sha256sum -c - \
    && tar -xzf /tmp/gh.tgz -C /tmp \
    && mv "/tmp/gh_${GH_CLI_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
    && chmod +x /usr/local/bin/gh \
    && rm -rf /tmp/gh.tgz "/tmp/gh_${GH_CLI_VERSION}_linux_amd64"

# Install the buildx CLI plugin. The base ships the docker CLI without it,
# so anything asking for BuildKit -- `docker build --secret`, which is how a
# build gets a registry credential that lands in no layer -- died with
# "BuildKit is enabled but the buildx component is missing or broken".
# Classic `docker build` keeps working exactly as before; this only adds the
# capability.
ARG BUILDX_VERSION=v0.39.1
ARG BUILDX_SHA256=903090816da68f8bc1a2ff5346dd163a5adacfce4548d003c75df42cd47a9bf4
RUN mkdir -p /usr/libexec/docker/cli-plugins \
    && curl -fsSL "https://github.com/docker/buildx/releases/download/${BUILDX_VERSION}/buildx-${BUILDX_VERSION}.linux-amd64" \
       -o /usr/libexec/docker/cli-plugins/docker-buildx \
    && echo "${BUILDX_SHA256}  /usr/libexec/docker/cli-plugins/docker-buildx" | sha256sum -c - \
    && chmod +x /usr/libexec/docker/cli-plugins/docker-buildx

# Verify installations
RUN java -version \
    && scala -version \
    && sbt --version \
    && node -v \
    && npm -v \
    && yarn -v \
    && pnpm -v \
    && rustc --version \
    && cargo --version \
    && test "$(rustc --version | cut -d' ' -f2)" = "${RUST_VERSION}" \
    && cargo audit --version \
    && helm version \
    && yq --version \
    && gh --version \
    && docker buildx version

# Ensure PATH is available for runner user in all contexts
RUN echo 'export PATH="/usr/local/sbt/bin:${PATH}"' >> /etc/profile.d/sbt.sh \
    && chmod +x /etc/profile.d/sbt.sh

# Pre-create directories that npm/pnpm/jgit will need and set proper ownership
# Make /home/runner world-writable so runner can create subdirectories
RUN mkdir -p /home/runner/.config /home/runner/.cache /home/runner/.npm /home/runner/.sbt /home/runner/.ivy2 \
    && chown -R runner:runner /home/runner \
    && chown -R runner:runner /runnertmp \
    && chmod -R 755 /home/runner

USER runner

# Ensure runner user cank write to home directory
RUN mkdir -p ~/.config/jgit ~/.cache ~/.npm ~/.sbt ~/.ivy2

# Set PATH for runner user
ENV PATH="/usr/local/cargo/bin:/usr/local/sbt/bin:${PATH}"
