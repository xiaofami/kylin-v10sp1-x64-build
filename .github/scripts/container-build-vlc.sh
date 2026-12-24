#!/usr/bin/env bash
#
# 在 ubuntu:20.04（glibc 2.31 / Qt 5.12 / ffmpeg 4.2）容器内构建并校验 VLC Kylin deb。
#
# 由 workflow 以 root 身份调用：
#   docker run --rm -v "$GITHUB_WORKSPACE:/workspace" -w /workspace \
#     -e VLC_VERSION=3.0.21 -e PKG_REVISION=0kylin3 \
#     -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
#     ubuntu:20.04 bash /workspace/.github/scripts/container-build-vlc.sh
#
# 步骤：安装基础工具 → 调用 vlc/build-vlc-deb.sh 编译并拆成 7 个同名包 →
#       附上对应源码包 → 校验产物 → 生成 SHA256SUMS → 归还文件属主权。
#
set -Eeuo pipefail

VLC_VERSION="${VLC_VERSION:-3.0.21}"
PKG_REVISION="${PKG_REVISION:-0kylin3}"
HOST_UID="${HOST_UID:-0}"
HOST_GID="${HOST_GID:-0}"

log() { printf '\033[1;34m[container-vlc]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[container-vlc 错误]\033[0m %s\n' "$*" >&2; exit 1; }

printf '%s' "$VLC_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "VLC_VERSION 格式非法：$VLC_VERSION"
printf '%s' "$PKG_REVISION" | grep -Eq '^[0-9]+kylin[0-9]+$' || die "PKG_REVISION 格式非法：$PKG_REVISION"
case "$HOST_UID" in ''|*[!0-9]*) die "HOST_UID 非法：$HOST_UID" ;; esac
case "$HOST_GID" in ''|*[!0-9]*) die "HOST_GID 非法：$HOST_GID" ;; esac

PKG_VERSION="${VLC_VERSION}-${PKG_REVISION}"
WORK_DIR="/workspace/work-vlc"
DIST_DIR="/workspace/dist-vlc"

export DEBIAN_FRONTEND=noninteractive

log "VLC_VERSION=$VLC_VERSION PKG_VERSION=$PKG_VERSION"

# ---------- 1. 基础工具（VLC 自身的构建依赖由 vlc/build-vlc-deb.sh 以 root 身份安装）----------
log "apt-get update"
apt-get update
log "安装基础工具"
apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils python3 binutils file dpkg-dev \
  build-essential pkg-config \
  || die "基础工具安装失败"

# ---------- 2. 环境摘要 ----------
log "环境摘要"
while IFS= read -r line; do
  case "$line" in
    PRETTY_NAME=*|VERSION_ID=*) log "  $line" ;;
  esac
done < /etc/os-release
log "  ldd: $(ldd --version | head -n1)"
log "  gcc: $(gcc --version 2>/dev/null | head -n1 || echo '<未安装，脚本内安装>')"

# ---------- 3. 构建 ----------
rm -rf "$WORK_DIR" "$DIST_DIR"
mkdir -p "$WORK_DIR/tmp" "$DIST_DIR"
export TMPDIR="$WORK_DIR/tmp"

log "开始构建 VLC $VLC_VERSION"
VLC_VERSION="$VLC_VERSION" \
PKG_REVISION="$PKG_REVISION" \
PKG_VERSION="$PKG_VERSION" \
WORK="$WORK_DIR" \
DIST="$DIST_DIR" \
JOBS="${JOBS:-$(nproc)}" \
  bash /workspace/vlc/build-vlc-deb.sh

# ---------- 4. 附上对应源码包（GPL 合规）----------
src_tarball="$WORK_DIR/src/vlc-${VLC_VERSION}.tar.xz"
[ -f "$src_tarball" ] || die "找不到源码包：$src_tarball"
cp "$src_tarball" "$DIST_DIR/vlc-${VLC_VERSION}-source.tar.xz"

# ---------- 5. 校验 ----------
log "校验 7 个 deb"
bash /workspace/vlc/verify-vlc-debs.sh "$DIST_DIR" \
  --version "$VLC_VERSION" --revision "$PKG_REVISION" --max-glibc 2.31

# ---------- 6. SHA256SUMS ----------
log "生成 SHA256SUMS"
(
  cd "$DIST_DIR"
  sha256sum \
    vlc_${PKG_VERSION}_amd64.deb \
    libvlc5_${PKG_VERSION}_amd64.deb \
    libvlccore9_${PKG_VERSION}_amd64.deb \
    libvlc-bin_${PKG_VERSION}_amd64.deb \
    vlc-bin_${PKG_VERSION}_amd64.deb \
    vlc-data_${PKG_VERSION}_amd64.deb \
    vlc-plugin-base_${PKG_VERSION}_amd64.deb \
    "vlc-${VLC_VERSION}-source.tar.xz" > SHA256SUMS
)

# ---------- 7. 归还文件属主权 ----------
log "归还工作目录属主：${HOST_UID}:${HOST_GID}"
chown -R "${HOST_UID}:${HOST_GID}" /workspace/work-vlc /workspace/dist-vlc

# ---------- 8. 输出产物 ----------
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS"
log "完成"
