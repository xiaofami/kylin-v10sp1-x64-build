#!/usr/bin/env bash
#
# 在 ubuntu:20.04（glibc 2.31 / GLib 2.64）容器内构建并校验 uu-remote-linux 麒麟 deb。
#
# 由 workflow 以 root 身份调用：
#   docker run --rm -v "$GITHUB_WORKSPACE:/workspace" -w /workspace \
#     -e TAG="$TAG" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
#     ubuntu:20.04 bash /workspace/.github/scripts/container-build.sh
#
# 步骤：安装依赖 → 创建普通用户 builder → 降权运行构建脚本 → 校验 deb →
#       生成 GPL 对应源码包与 SHA256SUMS → 归还文件属主权。
#
set -Eeuo pipefail

TAG="${TAG:-}"
HOST_UID="${HOST_UID:-0}"
HOST_GID="${HOST_GID:-0}"

log() { printf '\033[1;34m[container]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[container 错误]\033[0m %s\n' "$*" >&2; exit 1; }

case "$TAG" in
  ''|*[!A-Za-z0-9._-]*) die "TAG 非法：$TAG" ;;
esac
printf '%s' "$TAG" | grep -Eq '^v[0-9]+(\.[0-9]+){1,3}$' || die "TAG 格式非法：$TAG（示例：v0.2.85）"

case "$HOST_UID" in ''|*[!0-9]*) die "HOST_UID 非法：$HOST_UID" ;; esac
case "$HOST_GID" in ''|*[!0-9]*) die "HOST_GID 非法：$HOST_GID" ;; esac

export DEBIAN_FRONTEND=noninteractive

# ---------- 1. 安装构建依赖 ----------
log "apt-get update"
apt-get update
log "安装构建依赖"
apt-get install -y --no-install-recommends \
  build-essential pkg-config \
  libx11-dev libxext-dev libxtst-dev libxfixes-dev libgtk-3-dev \
  ffmpeg dpkg-dev binutils python3 curl git ca-certificates \
  || die "apt-get install 失败；请检查 ubuntu:20.04 软件源（含 universe 的 ffmpeg）"

# ---------- 2. 环境摘要 ----------
log "环境摘要"
while IFS= read -r line; do
  case "$line" in
    PRETTY_NAME=*|VERSION_ID=*) log "  $line" ;;
  esac
done < /etc/os-release
log "  ldd: $(ldd --version | head -n1)"
log "  glib: $(pkg-config --modversion glib-2.0)"
log "  gcc: $(gcc --version | head -n1)"
ffmpeg_ver="$(ffmpeg -version 2>/dev/null | head -n2 || true)"
if [ -z "$ffmpeg_ver" ]; then
  die "ffmpeg 不可用"
fi
while IFS= read -r line; do
  [ -n "$line" ] && log "  ffmpeg: $line"
done <<<"$ffmpeg_ver"

# ---------- 3. 普通用户与目录 ----------
log "创建普通用户 builder"
if ! id -u builder >/dev/null 2>&1; then
  useradd -m -s /bin/bash builder
fi

WORK_DIR="/workspace/work"
DIST_DIR="/workspace/dist"
mkdir -p "$WORK_DIR" "$DIST_DIR"
chown builder:builder "$WORK_DIR" "$DIST_DIR"

# ---------- 4. 以 builder 身份构建 ----------
log "开始构建 $TAG（builder 用户）"
runuser -u builder -- env HOME=/home/builder CI=true \
  bash /workspace/scripts/uu-remote-kylin-build.sh \
  --ref "$TAG" --suffix +kylin1 \
  --work-dir "$WORK_DIR" --out-dir "$DIST_DIR"

SRC="$WORK_DIR/uu-remote-linux"
[ -d "$SRC/.git" ] || die "构建后找不到源码目录：$SRC"

# ---------- 5. 定位并校验 deb ----------
shopt -s nullglob
debs=("$DIST_DIR"/uu-remote-linux_*+kylin1_amd64.deb)
shopt -u nullglob
[ "${#debs[@]}" -eq 1 ] || die "期望 dist 下恰好 1 个 deb，实际 ${#debs[@]} 个"
DEB="${debs[0]}"
log "校验 deb：$DEB"
runuser -u builder -- env HOME=/home/builder CI=true \
  bash /workspace/scripts/verify-deb.sh "$DEB" --max-glibc 2.31 --suffix +kylin1

# ---------- 6. 生成 GPL 对应源码包 ----------
version_full="$(dpkg-deb -f "$DEB" Version)"
[ -n "$version_full" ] || die "无法读取 deb Version"
version="${version_full%+kylin1}"
[ -n "$version" ] || die "无法从 Version 推导版本号：$version_full"
src_base="uu-remote-linux-${version}-source-for-kylin1"
stage_parent="$WORK_DIR/source-stage"
stage="$stage_parent/$src_base"

log "生成对应源码包：$src_base.tar.gz"
rm -rf "$stage_parent"
mkdir -p "$stage"
tar -C "$SRC" --exclude='./target' --exclude='./.git' -cf - . | tar -C "$stage" -xf -
chown -R builder:builder "$stage_parent"

runuser -u builder -- bash -c '
set -Eeuo pipefail
src=$1; stage=$2; tag=$3; repo=/workspace
git -C "$src" add -A -N -- . >/dev/null 2>&1 || true
git -C "$src" diff HEAD > "$stage/kylin-changes.patch" || true
git -C "$src" rev-parse HEAD > "$stage/SOURCE_COMMIT"
printf "%s\n" "$tag" > "$stage/UPSTREAM_TAG"
mkdir -p "$stage/build-scripts/scripts" "$stage/build-scripts/.github/workflows" "$stage/build-scripts/.github/scripts"
cp "$repo/scripts/uu-remote-kylin-build.sh" "$repo/scripts/verify-deb.sh" "$stage/build-scripts/scripts/"
cp "$repo/.github/workflows/build.yml" "$stage/build-scripts/.github/workflows/build.yml"
cp "$repo/.github/scripts/container-build.sh" "$stage/build-scripts/.github/scripts/container-build.sh"
tar -C "$4" -czf "$5/$6.tar.gz" "$6"
' builder "$SRC" "$stage" "$TAG" "$stage_parent" "$DIST_DIR" "$src_base"

# ---------- 7. SHA256SUMS ----------
log "生成 SHA256SUMS"
runuser -u builder -- bash -c '
set -Eeuo pipefail
cd "$1"
sha256sum uu-remote-linux_*.deb uu-remote-linux-*-source-for-kylin1.tar.gz > SHA256SUMS
' builder "$DIST_DIR"

# ---------- 8. 归还文件属主权 ----------
log "归还工作目录属主：${HOST_UID}:${HOST_GID}"
chown -R "${HOST_UID}:${HOST_GID}" /workspace/work /workspace/dist

# ---------- 9. 输出产物 ----------
ls -l "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS"
log "完成"
