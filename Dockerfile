# syntax=docker/dockerfile:1
#
# Generator image: everything needed to turn a folder of .proto files into the
# C++/Python wrappers, the CMake project and the JSON Schemas, and to compile
# the generated code with the same protobuf release.
#
#   docker run --rm -v $PWD/proto:/in:ro -v $PWD/out:/out \
#     ghcr.io/eagletrt/serializers:<version> generate|python|cpp|check
#
# The toolchain versions are pinned here: the same image always produces the
# same output. Published on ghcr.io on every `vX.Y.Z` tag (see
# .github/workflows/docker.yaml).

# The protobuf release used everywhere: protoc, the Python runtime
# (protobuf 7.<release> in requirements.txt) and the C++ library. This is the
# version the consumers must use too: it is written into the generated code
# (PROTOBUF_VERSION) and the generated CMakeLists.txt checks it.
# To change it: PROTOC_VERSION, the protoc and protobuf checksums below and
# requirements.txt, all together. The build fails if they do not match.
ARG PROTOC_VERSION=36.2
# Abseil for the C++ library: the same release that vcpkg uses with
# protobuf 7.36.2, so that the image matches the projects built with vcpkg.
ARG ABSEIL_VERSION=20260107.1

# ---- Stage 1: protoc-gen-jsonschema, built at a pinned commit ----------------
# The project has no semver tags that Go can resolve, so `@latest` is a moving
# target: pin the commit instead (this one is the HEAD of 2024-02-12).
#
# The stage runs on the build machine and cross-compiles for the target
# platform, so the arm64 variant is not built under QEMU emulation. With
# CGO_ENABLED=0 the binary is static. `go install` puts cross-compiled binaries
# in bin/<os>_<arch>/, hence the `find`.
FROM --platform=$BUILDPLATFORM golang:1.24-bookworm AS jsonschema
ARG TARGETOS
ARG TARGETARCH
ARG JSONSCHEMA_REF=73d5723042b812758310ea5ef661a273f0faa9ed
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go install \
        github.com/chrusty/protoc-gen-jsonschema/cmd/protoc-gen-jsonschema@${JSONSCHEMA_REF} \
    && mkdir /out \
    && find "$(go env GOPATH)/bin" -type f -name protoc-gen-jsonschema -exec mv {} /out/ \; \
    && test -x /out/protoc-gen-jsonschema

# ---- Stage 2: protoc, from the official release -----------------------------
# The checksums are the sha256 digests that GitHub shows for the release
# assets; ADD fails the build if a download does not match.
FROM scratch AS protoc-amd64
ARG PROTOC_VERSION
ADD --checksum=sha256:121f6c7afe1d4d0e3ea6aab9432038599250134cbf4474cb1167d2c7decd4278 \
    https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/protoc-${PROTOC_VERSION}-linux-x86_64.zip /protoc.zip
FROM scratch AS protoc-arm64
ARG PROTOC_VERSION
ADD --checksum=sha256:8b8f18bd2b30346efbc698dd5a73dd7c805f3ef8380f6dfc95c768f3f1852f6a \
    https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/protoc-${PROTOC_VERSION}-linux-aarch_64.zip /protoc.zip
FROM protoc-${TARGETARCH} AS protoc

# ---- Stage 3: the protobuf C++ library, from the same release ---------------
# Built from source because the Debian package is a different release. Only the
# library is built (protoc comes from stage 2). It is installed in
# /opt/protobuf, with Abseil, and used by `cpp` and `check` to compile the
# generated code. Same base image as the final stage, so same compiler and libc.
FROM python:3.14-slim-trixie AS protobuf-cpp
ARG PROTOC_VERSION
ARG ABSEIL_VERSION
RUN apt-get update \
    && apt-get install -y --no-install-recommends g++ cmake ninja-build \
    && rm -rf /var/lib/apt/lists/*
ADD --checksum=sha256:4314e2a7cbac89cac25a2f2322870f343d81579756ceff7f431803c2c9090195 \
    https://github.com/abseil/abseil-cpp/releases/download/${ABSEIL_VERSION}/abseil-cpp-${ABSEIL_VERSION}.tar.gz /src/abseil.tar.gz
ADD --checksum=sha256:3d9642a662d10e68ebae5e53f14dcce5105684212d5078f8e0d47d1ab3ae6b64 \
    https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/protobuf-${PROTOC_VERSION}.tar.gz /src/protobuf.tar.gz
WORKDIR /src
RUN tar xzf abseil.tar.gz && tar xzf protobuf.tar.gz \
    && cmake -S abseil-cpp-${ABSEIL_VERSION} -B build-absl -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=17 \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DABSL_PROPAGATE_CXX_STD=ON \
        -DABSL_BUILD_TESTING=OFF -DCMAKE_INSTALL_PREFIX=/opt/protobuf \
    && cmake --build build-absl && cmake --install build-absl \
    && cmake -S protobuf-${PROTOC_VERSION} -B build-protobuf -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=17 \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_CONFORMANCE=OFF \
        -Dprotobuf_BUILD_EXAMPLES=OFF -Dprotobuf_BUILD_PROTOC_BINARIES=OFF \
        -Dprotobuf_BUILD_LIBUPB=OFF -Dprotobuf_WITH_ZLIB=OFF \
        -Dprotobuf_LOCAL_DEPENDENCIES_ONLY=ON \
        -DCMAKE_PREFIX_PATH=/opt/protobuf -DCMAKE_INSTALL_PREFIX=/opt/protobuf \
    && cmake --build build-protobuf && cmake --install build-protobuf

# ---- Stage 4: generator ------------------------------------------------------
FROM python:3.14-slim-trixie

# The C++ toolchain used by `cpp` and `check` to compile the generated code.
RUN apt-get update \
    && apt-get install -y --no-install-recommends g++ cmake ninja-build \
    && rm -rf /var/lib/apt/lists/*
COPY --from=protobuf-cpp /opt/protobuf /opt/protobuf

# protoc (bin/protoc and the well-known types in include/) goes to /usr/local.
# The zip does not keep the executable bit, hence the chmod. The build fails if
# the binary does not report the expected version.
ARG PROTOC_VERSION
RUN --mount=from=protoc,source=/protoc.zip,target=/tmp/protoc.zip \
    python3 -m zipfile -e /tmp/protoc.zip /usr/local \
    && chmod 755 /usr/local/bin/protoc \
    && rm -f /usr/local/readme.txt \
    && protoc --version | grep -qx "libprotoc ${PROTOC_VERSION}"

# The Python dependencies, protobuf included, are pinned in requirements.txt.
WORKDIR /opt/serializers
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && python3 -c "import google.protobuf as p, sys; v = p.__version__.split('.', 1)[1]; sys.exit(0 if v == '${PROTOC_VERSION}' else f'protobuf {p.__version__} in requirements.txt is not the release ${PROTOC_VERSION}')" \
    && echo "${PROTOC_VERSION}" > PROTOBUF_VERSION

COPY --from=jsonschema /out/protoc-gen-jsonschema /usr/local/bin/protoc-gen-jsonschema
COPY src ./src
COPY scripts ./scripts
COPY docker/serializers.sh /usr/local/bin/serializers
RUN chmod +x /usr/local/bin/serializers scripts/compile_proto.sh scripts/generate_pb scripts/generate_schemas \
    && for cmd in generate check clean; do ln -s serializers "/usr/local/bin/$cmd"; done
# No `python` or `cpp` shortcuts: they would hide the Python interpreter and the
# C preprocessor. Use `serializers python` / `serializers cpp` (with docker run,
# the entrypoint is already `serializers`: `docker run ... <image> python`).
# /opt/serializers stays read-only: every run works in a temporary copy, so the
# container can run as any user (docker run --user) and with --read-only
# (plus a tmpfs on /tmp).

ARG VERSION=dev
ENV SERIALIZERS_VERSION=${VERSION} \
    CMAKE_PREFIX_PATH=/opt/protobuf \
    HOME=/tmp \
    PYTHONDONTWRITEBYTECODE=1

ENTRYPOINT ["serializers"]
CMD ["generate"]
