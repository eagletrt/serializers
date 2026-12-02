#!/usr/bin/env bash
# Entrypoint of the generator image.
#
#   serializers generate [--in DIR] [--out DIR] [--force]   everything: C++ and Python wrappers, CMake project, protos, JSON Schemas
#   serializers python   [--in DIR] [--out DIR] [--force]   Python wrappers with their _pb2 modules (and .pyi stubs)
#   serializers cpp      [--in DIR] [--out DIR] [--force]   C++ wrappers with their .pb.h/.pb.cc files, compiled to check them
#   serializers check    [--in DIR]                         generate, run the Python tests and compile the C++ code
#   serializers clean    [--out DIR]                        remove the files that a previous run wrote
#
# `generate`, `check` and `clean` are also installed as commands. `python` and
# `cpp` are not (they would hide the interpreter and the C preprocessor): in a
# Dockerfile use `RUN serializers python --out /out`.
#
# Defaults: --in /in (read-only is fine), --out /out.
#
# The output always contains PROTOBUF_VERSION: the protobuf release of the
# image, which the code that uses it must use too.
#
# A run writes into an empty folder, or into a folder that a previous run
# created. It refuses any other non-empty folder unless --force is given.
# Only the files listed in the folder's manifest (the ones a previous run
# wrote) are ever deleted, so a wrong --out cannot remove unrelated files.
set -euo pipefail

HOME_DIR="${SERIALIZERS_HOME:-/opt/serializers}"
IN_DIR="${SERIALIZERS_IN:-/in}"
OUT_DIR="${SERIALIZERS_OUT:-/out}"
FORCE=0
# The generator and compile_proto.sh expect the output folder to be relative to
# the sources, so the code is built in a temporary copy of the generator and
# copied to --out at the end. /opt/serializers itself is never written.
BUILD_DIR="serializers"
MARKER=".serializers-version"
MANIFEST=".serializers-manifest"

usage() {
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
}

cmd="$(basename "$0")"
if [ "$cmd" = "serializers" ] || [ "$cmd" = "serializers.sh" ]; then
    cmd="${1:-generate}"
    [ $# -gt 0 ] && shift
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --in)    IN_DIR="${2:?--in needs a directory}"; shift 2 ;;
        --out)   OUT_DIR="${2:?--out needs a directory}"; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option '$1'" >&2; usage >&2; exit 2 ;;
    esac
done

# Generate the wrappers in $WORK_DIR/$BUILD_DIR. With "schemas", the JSON
# Schemas too (they need the protoc plugin and are only published).
build() {
    if [ ! -d "$IN_DIR" ] || ! find "$IN_DIR" -name '*.proto' -print -quit | grep -q .; then
        echo "error: no .proto files in '$IN_DIR' (mount them with -v <proto dir>:/in:ro)" >&2
        exit 2
    fi
    IN_DIR="$(cd "$IN_DIR" && pwd)"
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "$WORK_DIR"' EXIT
    cp -R "$HOME_DIR/src" "$HOME_DIR/scripts" "$WORK_DIR"/
    chmod -R u+w "$WORK_DIR"
    cd "$WORK_DIR"
    python3 src/generator/main.py "$IN_DIR" "$BUILD_DIR"
    cp "$HOME_DIR/PROTOBUF_VERSION" "$BUILD_DIR/PROTOBUF_VERSION"
    if [ "${1:-}" = "schemas" ]; then
        scripts/generate_schemas "$BUILD_DIR/proto" "$BUILD_DIR"
    fi
}

# The .proto files that the generator wrote in $BUILD_DIR/proto (their package
# is prefixed with "Pb", which the wrappers expect), relative to that folder.
built_protos() {
    (cd "$BUILD_DIR/proto" && find . -type f -name '*.proto' | sed 's|^\./||' | LC_ALL=C sort)
}

# The _pb2 modules and .pyi stubs next to the Python wrappers: with py/ in
# sys.path, `from can import can_send_pb2` finds py/can/can_send_pb2.py.
build_python() {
    mapfile -t protos < <(built_protos)
    protoc -I "$BUILD_DIR/proto" --experimental_allow_proto3_optional \
        --python_out="$BUILD_DIR/py" --pyi_out="$BUILD_DIR/py" "${protos[@]}"
    echo "[serializers] generated the _pb2 modules of ${#protos[@]} .proto files"
}

# The .pb.h/.pb.cc files in pb/, then the whole C++ project (wrappers and pb
# files, see CMakeLists.txt) compiled against the protobuf C++ library of the
# image. The compiled library is only a check: it is not copied to --out.
build_cpp() {
    mapfile -t protos < <(built_protos)
    mkdir -p "$BUILD_DIR/pb"
    protoc -I "$BUILD_DIR/proto" --experimental_allow_proto3_optional \
        --cpp_out="$BUILD_DIR/pb" "${protos[@]}"
    echo "[serializers] generated the .pb.h/.pb.cc files of ${#protos[@]} .proto files"
    cmake -S "$BUILD_DIR" -B "$WORK_DIR/cmake-build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH=/opt/protobuf
    cmake --build "$WORK_DIR/cmake-build"
    echo "[serializers] the C++ code compiles with protobuf $(cat "$BUILD_DIR/PROTOBUF_VERSION")"
}

# Copy the listed entries of $BUILD_DIR into --out, replacing what a previous
# run wrote there, and record what was written.
publish() {
    local stage="$WORK_DIR/stage"
    mkdir -p "$stage"
    for entry in "$@"; do
        [ -e "$BUILD_DIR/$entry" ] && cp -R "$BUILD_DIR/$entry" "$stage/"
    done
    remove_generated
    cp -R "$stage"/. "$OUT_DIR"/
    (cd "$stage" && find . -type f | LC_ALL=C sort) > "$OUT_DIR/$MANIFEST"
    echo "${SERIALIZERS_VERSION:-unknown}" > "$OUT_DIR/$MARKER"
    echo "[serializers] $cmd: code written in $OUT_DIR (generator ${SERIALIZERS_VERSION:-unknown}, protobuf $(cat "$BUILD_DIR/PROTOBUF_VERSION"))"
}

# Resolve --out (the commands cd into a temporary folder) and refuse a
# non-empty folder that no previous run created, before doing any work.
check_out_dir() {
    mkdir -p "$OUT_DIR"
    OUT_DIR="$(cd "$OUT_DIR" && pwd)"
    if [ ! -e "$OUT_DIR/$MARKER" ] && [ -n "$(ls -A "$OUT_DIR")" ] && [ "$FORCE" != 1 ]; then
        echo "error: '$OUT_DIR' is not empty and was not created by serializers." >&2
        echo "       Use an empty folder, or --force to write into it anyway" >&2
        echo "       (files with the same name are overwritten, nothing else is deleted)." >&2
        exit 2
    fi
}

# Delete the files listed in the manifest of $OUT_DIR, then the folders that
# became empty because of it. Anything else in $OUT_DIR is left alone.
remove_generated() {
    [ -f "$OUT_DIR/$MANIFEST" ] || return 0
    (
        cd "$OUT_DIR"
        while IFS= read -r file; do
            case "$file" in
                ./*/../*|./../*|*/..) continue ;; # never leave the folder
                ./*) rm -f -- "$file" ;;
            esac
        done < "$MANIFEST"
        sed -n 's|^\./\(.*\)/[^/]*$|\1|p' "$MANIFEST" | sort -ru | while IFS= read -r dir; do
            rmdir -p --ignore-fail-on-non-empty -- "$dir" 2>/dev/null || true
        done
        rm -f -- "$MANIFEST" "$MARKER"
    )
}

case "$cmd" in
    generate)
        check_out_dir
        build schemas
        publish CMakeLists.txt serializers.h inc src py proto schemas PROTOBUF_VERSION
        ;;
    python)
        check_out_dir
        build
        build_python
        publish py PROTOBUF_VERSION
        ;;
    cpp)
        check_out_dir
        build
        build_cpp
        publish CMakeLists.txt serializers.h inc src pb PROTOBUF_VERSION
        ;;
    check)
        build schemas
        scripts/compile_proto.sh
        pytest --verbose -p no:cacheprovider
        build_cpp
        ;;
    clean)
        if [ ! -d "$OUT_DIR" ] || [ ! -e "$OUT_DIR/$MARKER" ]; then
            echo "[serializers] nothing to clean in $OUT_DIR"
            exit 0
        fi
        OUT_DIR="$(cd "$OUT_DIR" && pwd)"
        remove_generated
        echo "[serializers] removed the generated files from $OUT_DIR"
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        echo "error: unknown command '$cmd'" >&2
        usage >&2
        exit 2
        ;;
esac
