# Image for the "GTK4 editor smoke" CI job: the GTK4 and X11 packages it needs, installed once instead of on every run.
# Bump IMAGE_VERSION in .github/workflows/ci-image.yml and the tag in ci.yml together when this file changes.
FROM ubuntu:24.04

LABEL org.opencontainers.image.source="https://github.com/getminga/minga"
LABEL org.opencontainers.image.description="Minga GTK4 CI toolchain and smoke-test dependencies"

ENV DEBIAN_FRONTEND=noninteractive

# The first group is what the job installed on the bare runner. The second group is what a plain Ubuntu image lacks but hosted runners ship: a C toolchain for CGO and Mix NIFs, git for checkout, zstd and tar for actions/cache, and the libraries the prebuilt Erlang from setup-beam links against.
RUN apt-get update \
    && apt-get install -y \
        libgtk-4-dev libgirepository1.0-dev xvfb xauth xdotool fonts-dejavu-core at-spi2-core python3-pyatspi dbus-daemon \
        build-essential pkg-config git curl ca-certificates unzip xz-utils zstd tar python3 make libssl-dev libncurses-dev \
    && rm -rf /var/lib/apt/lists/*
