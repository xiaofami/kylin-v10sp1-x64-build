#!/usr/bin/env bash
#
# 在 ubuntu:20.04（glibc 2.31）容器内把上游 Mister Download Manager 官方 deb
# 重打包为银河麒麟 V10 SP1 可安装的 deb。
#
# 由 workflow 以 root 身份调用：
#   docker run --rm -v "$GITHUB_WORKSPACE:/workspace" -w /workspace \
#     -e TAG=v0.6.1 -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
#     ubuntu:20.04 bash /workspace/misterdownload-manager/container-build.sh
#
# 步骤：安装工具 → 下载上游 deb → 调用构建脚本重打包 → 校验 deb →
#       生成对应源码包与 SHA256SUMS → 归还文件属主权。
#
set -Eeuo pipefail

TAG="${TAG:-}"
HOST_UID="${HOST_UID:-0}"
HOST_GID="${HOST_GID:-0}"

log() { printf '\033[1;34m[container-mdm]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[container-mdm 错误]\033[0m %s\n' "$*" >&2; exit 1; }

case "$TAG" in
  ''|*[!A-Za-z0-9._-]*) die "TAG 非法：$TAG" ;;
esac
printf '%s' "$TAG" | grep -Eq '^v[0-9]+(\.[0-9]+){1,3}$' || die "TAG 格式非法：$TAG（示例：v0.6.1）"
case "$HOST_UID" in ''|*[!0-9]*) die "HOST_UID 非法：$HOST_UID" ;; esac
case "$HOST_GID" in ''|*[!0-9]*) die "HOST_GID 非法：$HOST_GID" ;; esac

VERSION="${TAG#v}"
UPSTREAM_REPO="anefzaoui/misterdownloadmanager"
UPSTREAM_URL="https://github.com/${UPSTREAM_REPO}/releases/download/${TAG}/MisterDownloadManager-${VERSION}-linux-x86_64.deb"

WORK_DIR="/workspace/work-mdm"
DIST_DIR="/workspace/dist-mdm"

export DEBIAN_FRONTEND=noninteractive

# ---------- 1. 安装工具 ----------
log "apt-get update"
apt-get update
log "安装打包工具"
apt-get install -y --no-install-recommends \
  ca-certificates curl git gcc libc6-dev \
  dpkg-dev binutils patchelf python3 python3-pyelftools \
  || die "apt-get install 失败"

# ---------- 2. 环境摘要 ----------
log "环境摘要"
while IFS= read -r line; do
  case "$line" in
    PRETTY_NAME=*|VERSION_ID=*) log "  $line" ;;
  esac
done < /etc/os-release
log "  ldd: $(ldd --version | head -n1)"
log "  gcc: $(gcc --version | head -n1)"

# ---------- 3. 下载上游 deb ----------
rm -rf "$WORK_DIR" "$DIST_DIR"
mkdir -p "$WORK_DIR/upstream" "$DIST_DIR"

upstream_deb="$WORK_DIR/upstream/MisterDownloadManager-${VERSION}-linux-x86_64.deb"
log "下载上游 deb：$UPSTREAM_URL"
for attempt in 1 2 3; do
  if curl -fSL --retry 3 --retry-delay 3 -o "$upstream_deb" "$UPSTREAM_URL"; then
    break
  fi
  [ "$attempt" -lt 3 ] || die "下载上游 deb 失败：$UPSTREAM_URL"
  sleep $((attempt * 3))
done
[ -s "$upstream_deb" ] || die "上游 deb 为空：$upstream_deb"
log "  大小：$(stat -c '%s' "$upstream_deb") 字节"

# 下载上游校验和（若存在）
sums_url="https://github.com/${UPSTREAM_REPO}/releases/download/${TAG}/SHA256SUMS.txt"
if curl -fsSL -o "$WORK_DIR/upstream/SHA256SUMS.txt" "$sums_url" 2>/dev/null; then
  log "校验上游 SHA256"
  (cd "$WORK_DIR/upstream" && grep "MisterDownloadManager-${VERSION}-linux-x86_64.deb" SHA256SUMS.txt | sha256sum -c -) \
    || die "上游 deb SHA256 校验失败"
else
  log "上游未提供 SHA256SUMS.txt，跳过上游校验"
fi

# ---------- 4. 重打包 ----------
log "重打包为 Kylin 版"
bash /workspace/misterdownload-manager/misterdownloadmanager-kylin-build.sh \
  --deb "$upstream_deb" --work-dir "$WORK_DIR/build" --out-dir "$DIST_DIR"

# ---------- 5. 定位产物 ----------
shopt -s nullglob
debs=("$DIST_DIR"/MisterDownloadManager-*+kylin1-linux-x86_64-kylin.deb)
shopt -u nullglob
[ "${#debs[@]}" -eq 1 ] || die "期望 dist 下恰好 1 个 deb，实际 ${#debs[@]} 个"
DEB="${debs[0]}"

# ---------- 6. 校验 ----------
log "校验 deb"
bash /workspace/misterdownload-manager/verify-deb.sh "$DEB" --max-glibc 2.31 --suffix +kylin1

# ---------- 7. 源码包（GPL 合规：包含上游 deb、本仓库重打包脚本与 workflow）----------
SRC_BASE="misterdownloadmanager-${VERSION}-source-for-kylin1"
stage_parent="$WORK_DIR/source-stage"
stage="$stage_parent/$SRC_BASE"
log "生成源码包：${SRC_BASE}.tar.gz"
rm -rf "$stage_parent"
mkdir -p "$stage/build-scripts/misterdownload-manager" "$stage/build-scripts/.github/workflows"
cp "$upstream_deb" "$stage/MisterDownloadManager-${VERSION}-linux-x86_64.deb"
[ -f "$WORK_DIR/upstream/SHA256SUMS.txt" ] && cp "$WORK_DIR/upstream/SHA256SUMS.txt" "$stage/upstream-SHA256SUMS.txt"
{
  echo "upstream=${UPSTREAM_REPO}"
  echo "tag=${TAG}"
  echo "deb=MisterDownloadManager-${VERSION}-linux-x86_64.deb"
  echo "url=${UPSTREAM_URL}"
} > "$stage/SOURCE_INFO.txt"
cp /workspace/misterdownload-manager/misterdownloadmanager-kylin-build.sh \
   /workspace/misterdownload-manager/verify-deb.sh \
   /workspace/misterdownload-manager/container-build.sh \
   /workspace/misterdownload-manager/gen_verneed.py \
   /workspace/misterdownload-manager/fixelf_targets.py \
   /workspace/misterdownload-manager/mdmcompat.c \
   /workspace/misterdownload-manager/README.md \
   "$stage/build-scripts/misterdownload-manager/"
cp /workspace/.github/workflows/build-misterdownloadmanager.yml \
   "$stage/build-scripts/.github/workflows/build-misterdownloadmanager.yml"
tar -C "$stage_parent" -czf "$DIST_DIR/${SRC_BASE}.tar.gz" "$SRC_BASE"

# ---------- 8. SHA256SUMS ----------
log "生成 SHA256SUMS"
(
  cd "$DIST_DIR"
  sha256sum \
    "$(basename "$DEB")" \
    "${SRC_BASE}.tar.gz" > SHA256SUMS
)

# ---------- 9. 归还文件属主权 ----------
log "归还工作目录属主：${HOST_UID}:${HOST_GID}"
chown -R "${HOST_UID}:${HOST_GID}" "$WORK_DIR" "$DIST_DIR"

# ---------- 10. 输出产物 ----------
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS"
log "完成"
