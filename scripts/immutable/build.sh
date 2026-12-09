#!/bin/bash
#
# 不可变镜像独立构建入口。
#
# 该脚本只使用 scripts/immutable/ 下的配置、chroot 与输出目录，不读取
# scripts/.getopt.sh，不修改 scripts/build.sh、scripts/auto/** 或
# scripts/lingmo-config/**。默认 Live 流水线不受影响。

set -e
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

LINGMO_DIST="trixie"
LINGMO_ARCH=""
LINGMO_VARIANT="default"
NO_CLEAN=""
ACTION=""
VERBOSE=""
HOST_ARCH="$(dpkg --print-architecture)"
TARGET_DIR="$SCRIPT_DIR/images"
BUILD_LOG="$SCRIPT_DIR/build.log"
SUDO="sudo"

# 版本事实来源与默认流水线保持一致：读取 lingmo-hacks.chroot 的字段。
# 只读解析，不执行该脚本。
HACKS_CHROOT="$SCRIPT_DIR/../lingmo-config/common/hooks/live/lingmo-hacks.chroot"
SYS_VERSION="$(sed -n 's/^VERSION="\(.*\)"/\1/p' "$HACKS_CHROOT" 2>/dev/null | head -n1 || true)"
SYS_VERSION="${SYS_VERSION:-5.0}"
BUILD_VER="$(sed -n 's/^BUILD_VER="\(.*\)"/\1/p' "$HACKS_CHROOT" 2>/dev/null | head -n1 || true)"
BUILD_VER="${BUILD_VER:-unknown}"

usage() {
    cat <<'EOF'
Usage: ./build.sh [options]

Options:
  -d, --distribution <dist>  Debian distribution (default: trixie)
  -a, --arch <arch>          Target architecture (default: dpkg --print-architecture)
      --variant <name>       Variant: default, everything, minimal (default: default)
      --clean                Clean the immutable build tree and exit
      --no-clean             Keep the previous build tree
      --get-image-path       Print the target image path and exit
  -v, --verbose              Show command output in addition to build.log
  -h, --help                 Show this help
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
    -d | --distribution)
        LINGMO_DIST="$2"
        shift 2
        ;;
    -a | --arch)
        LINGMO_ARCH="$2"
        shift 2
        ;;
    --variant)
        LINGMO_VARIANT="$2"
        shift 2
        ;;
    --clean)
        ACTION="clean"
        shift 1
        ;;
    --no-clean)
        NO_CLEAN="1"
        shift 1
        ;;
    --get-image-path)
        ACTION="get-image-path"
        shift 1
        ;;
    -v | --verbose)
        VERBOSE="1"
        shift 1
        ;;
    -h | --help)
        usage
        ;;
    --)
        shift
        break
        ;;
    *)
        echo "ERROR: Invalid command-line option: $1" >&2
        exit 1
        ;;
    esac
done

LINGMO_ARCH="${LINGMO_ARCH:-$HOST_ARCH}"
case "$LINGMO_ARCH" in
x64) LINGMO_ARCH="amd64" ;;
x86) LINGMO_ARCH="i386" ;;
esac

TARGET_IMAGE="$TARGET_DIR/lingmoOS-${SYS_VERSION}-immutable-${LINGMO_ARCH}.iso"

if [ "$ACTION" = "get-image-path" ]; then
    echo "$TARGET_IMAGE"
    exit 0
fi

# 只支持默认流水线已支持的 Live 架构组合，避免悄悄产出未验证镜像。
if [ "$HOST_ARCH" != "$LINGMO_ARCH" ]; then
    case "$HOST_ARCH/$LINGMO_ARCH" in
    amd64/i386 | i386/amd64) ;;
    *)
        echo "ERROR: Cannot build $LINGMO_ARCH image on $HOST_ARCH host." >&2
        exit 1
        ;;
    esac
fi

if [ "$(whoami)" != "root" ]; then
    if ! command -v "$SUDO" >/dev/null 2>&1; then
        echo "ERROR: $0 must run as root or with sudo available." >&2
        exit 1
    fi
else
    SUDO=""
fi

if [ ! -x "$SCRIPT_DIR/auto/config" ]; then
    echo "ERROR: $SCRIPT_DIR/auto/config is missing or not executable." >&2
    exit 1
fi

ver_live_build="$(dpkg-query -f '${Version}' -W live-build 2>/dev/null || true)"
if [ -z "$ver_live_build" ] || ! dpkg --compare-versions "$ver_live_build" ge "1:20230502"; then
    echo "ERROR: live-build (>= 1:20230502) is required, found '${ver_live_build:-none}'." >&2
    exit 1
fi
if ! printf '%s' "$ver_live_build" | grep -q '+lingmo'; then
    echo "ERROR: live-build must be the Lingmo branch (version contains '+lingmo')." >&2
    echo "       Found: $ver_live_build" >&2
    exit 1
fi

ver_debootstrap="$(dpkg-query -f '${Version}' -W debootstrap 2>/dev/null || true)"
if [ -z "$ver_debootstrap" ] || ! dpkg --compare-versions "$ver_debootstrap" ge "1.0.97"; then
    echo "ERROR: debootstrap (>= 1.0.97) is required, found '${ver_debootstrap:-none}'." >&2
    exit 1
fi

# 与默认流水线保持一致的介质目录与分层开关。auto/config 会读取这些变量
# 写入 --bootappend-live，initramfs/分层钩子也依赖它们。
export LB_LIVE_DIR="${LB_LIVE_DIR:-core.lm}"
export LINGMO_LAYERED_ROOTFS="${LINGMO_LAYERED_ROOTFS:-yes}"
export LINGMO_LAYER_MODULE="${LINGMO_LAYER_MODULE:-core}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

mkdir -p "$TARGET_DIR"
: >"$BUILD_LOG"

run_and_log() {
    if [ -n "$VERBOSE" ]; then
        printf 'RUNNING:' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
        "$@" 2>&1 | tee -a "$BUILD_LOG"
    else
        "$@" >>"$BUILD_LOG" 2>&1
    fi
}

as_root() {
    if [ -n "$SUDO" ]; then
        "$SUDO" "$@"
    else
        "$@"
    fi
}

clean_tree() {
    echo "I: cleaning immutable build tree" | tee -a "$BUILD_LOG"
    run_and_log as_root lb clean --purge || true
    as_root rm -rf "$SCRIPT_DIR/config" "$SCRIPT_DIR/binary" "$SCRIPT_DIR/chroot" \
        "$SCRIPT_DIR/cache" "$SCRIPT_DIR/.build" "$SCRIPT_DIR/live-image-"* || true
}

if [ "$ACTION" = "clean" ]; then
    clean_tree
    exit 0
fi

if [ -z "$NO_CLEAN" ]; then
    clean_tree
fi

echo "I: immutable image build: dist=$LINGMO_DIST arch=$LINGMO_ARCH variant=$LINGMO_VARIANT" | tee -a "$BUILD_LOG"

# lb config 会执行本目录下的 auto/config；auto/config 从 ../lingmo-config
# 读取基础配置并叠加 overlay/，不会写回默认流水线。
set +e
run_and_log as_root lb config -a "$LINGMO_ARCH" --distribution "$LINGMO_DIST" -- --variant "$LINGMO_VARIANT"
config_rc=$?
set -e
if [ $config_rc -ne 0 ]; then
    echo "ERROR: lb config failed; see $BUILD_LOG" >&2
    exit 2
fi

set +e
run_and_log as_root lb build
build_rc=$?
set -e

LIVE_IMAGE="$SCRIPT_DIR/live-image-${LINGMO_ARCH}.hybrid.iso"
if [ $build_rc -ne 0 ] || [ ! -f "$LIVE_IMAGE" ]; then
    echo "ERROR: immutable ISO build failed; see $BUILD_LOG" >&2
    exit 2
fi

mv -f "$LIVE_IMAGE" "$TARGET_IMAGE"
echo "I: image: $TARGET_IMAGE"
echo "I: build log: $BUILD_LOG"
