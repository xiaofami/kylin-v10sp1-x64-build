#!/usr/bin/env bash
#
# 在银河麒麟 V10 SP1（glibc 2.31 / GLib 2.64 / X11）上构建 UU 远程 Linux 被控端 deb。
#
# 功能：
#   1. 检查编译依赖（可选自动安装）
#   2. 检查/安装 Rust 工具链
#   3. 拉取 GitHub 源码，可指定分支、标签或提交
#   4. 自动应用 GLib < 2.68 的 g_memdup2 兼容补丁
#   5. cargo 编译、检查二进制 glibc 符号上限
#   6. 调用上游打包脚本生成 deb
#   7. 可选：安装 deb 并启用用户级 systemd 服务
#
# 用法：
#   ./uu-remote-kylin-build.sh [选项]
#
# 示例：
#   ./uu-remote-kylin-build.sh
#   ./uu-remote-kylin-build.sh --install-deps --install
#   ./uu-remote-kylin-build.sh --ref v0.2.66 --out-dir ~/uu-remote-kylin/dist
#
set -Eeuo pipefail

REPO_URL="https://github.com/VallierDev/uu-remote-linux.git"
DEFAULT_REF="main"
DEFAULT_SUFFIX="+kylin1"

BASE_DIR="${HOME}/uu-remote-kylin"
WORK_DIR="${BASE_DIR}/build"
OUT_DIR="${BASE_DIR}/dist"
REF="${DEFAULT_REF}"
SUFFIX="${DEFAULT_SUFFIX}"
FEATURES=""
CLEAN=false
INSTALL_DEPS=false
INSTALL=false
NO_RUST_INSTALL=false
SRC=""

usage() {
  cat <<'EOF'
在银河麒麟 V10（glibc 2.31 / GLib 2.64 / X11）上构建 UU 远程 Linux deb

用法：
  uu-remote-kylin-build.sh [选项]

选项：
  -w, --work-dir DIR      源码与构建目录（默认 ~/uu-remote-kylin/build）
  -o, --out-dir DIR       deb 输出目录（默认 ~/uu-remote-kylin/dist）
  -r, --ref REF           git 分支/标签/提交（默认 main）
  -s, --suffix SUFFIX     deb 版本后缀（默认 +kylin1，传空字符串则不加）
  -f, --features LIST     cargo 额外特性，例如 "wayland"（默认只编译 X11）
      --clean             先删除已有源码目录，强制重新克隆
      --install-deps      缺少 apt 依赖时自动 sudo apt-get 安装
      --install           打包后自动安装 deb 并启用用户服务
      --no-rust-install   缺少 Rust 或版本过旧时直接报错，不自动安装
  -h, --help              显示帮助

说明：
  * 请用普通桌面用户运行，不要用 root。
  * 默认只编译 X11 后端；当前麒麟 UKUI 是 X11，够用。
  * 自动补丁只针对 GLib < 2.68 缺少 g_memdup2 的问题，不修改业务逻辑。
EOF
}

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

retry() {
  local n=3 i
  for ((i = 1; i <= n; i++)); do
    if "$@"; then
      return 0
    fi
    warn "命令失败（第 ${i}/${n} 次）：$*"
    sleep $((i * 2))
  done
  return 1
}

version_lt() {
  # 判断 $1 < $2（版本号）
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
}

version_gt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

pkg_installed() {
  local status
  status="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
  grep -q 'install ok installed' <<<"$status"
}

abs_dir() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$PWD" "$1" ;;
  esac
}

# ---------- 参数解析 ----------
while [ $# -gt 0 ]; do
  case "$1" in
    -w|--work-dir)    WORK_DIR="$2"; shift 2 ;;
    -o|--out-dir)     OUT_DIR="$2"; shift 2 ;;
    -r|--ref)         REF="$2"; shift 2 ;;
    -s|--suffix)      SUFFIX="$2"; shift 2 ;;
    -f|--features)    FEATURES="$2"; shift 2 ;;
    --clean)          CLEAN=true; shift ;;
    --install-deps)   INSTALL_DEPS=true; shift ;;
    --install)        INSTALL=true; shift ;;
    --no-rust-install) NO_RUST_INSTALL=true; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "未知参数：$1（使用 --help 查看用法）" ;;
  esac
done

[ "$(id -u)" -eq 0 ] && die "请不要用 root 运行；请用当前桌面用户运行，安装阶段脚本会自己调用 sudo。"

WORK_DIR="$(abs_dir "$WORK_DIR")"
OUT_DIR="$(abs_dir "$OUT_DIR")"
SRC="$WORK_DIR/uu-remote-linux"
mkdir -p "$WORK_DIR" "$OUT_DIR"
LOG_DIR="$WORK_DIR/logs"
mkdir -p "$LOG_DIR"
RUN_LOG="$LOG_DIR/run-$(date +%Y%m%d-%H%M%S).log"
BUILD_LOG="$LOG_DIR/cargo-build.log"

# 所有输出同时写入日志；任何未捕获错误都打印日志位置。
exec > >(tee -a "$RUN_LOG") 2>&1
trap 'code=$?; printf "\n\033[1;31m[错误]\033[0m 脚本失败（第 %s 行，退出码 %s）\n日志：%s\n" "$LINENO" "$code" "$RUN_LOG" >&2; exit "$code"' ERR

log "工作目录：$WORK_DIR"
log "输出目录：$OUT_DIR"
log "日志文件：$RUN_LOG"

# ---------- 依赖检查 ----------
check_dependencies() {
  local missing_pkgs=() missing_cmds=()
  local pkg cmd

  for pkg in build-essential pkg-config libx11-dev libxext-dev libxtst-dev libxfixes-dev libgtk-3-dev ffmpeg; do
    pkg_installed "$pkg" || missing_pkgs+=("$pkg")
  done

  for cmd in git curl python3 gcc pkg-config objdump dpkg-deb dpkg-shlibdeps; do
    command -v "$cmd" >/dev/null 2>&1 || missing_cmds+=("$cmd")
  done

  # 命令 -> 软件包映射
  if ! command -v dpkg-shlibdeps >/dev/null 2>&1; then
    missing_pkgs+=("dpkg-dev")
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    missing_pkgs+=("python3")
  fi
  if ! command -v objdump >/dev/null 2>&1; then
    missing_pkgs+=("binutils")
  fi
  if ! command -v curl >/dev/null 2>&1; then
    missing_pkgs+=("curl")
  fi

  # 去重
  if [ ${#missing_pkgs[@]} -gt 0 ]; then
    mapfile -t missing_pkgs < <(printf '%s\n' "${missing_pkgs[@]}" | awk '!seen[$0]++')
  fi

  if [ ${#missing_cmds[@]} -gt 0 ] || [ ${#missing_pkgs[@]} -gt 0 ]; then
    warn "缺少命令：${missing_cmds[*]:-无}"
    warn "缺少软件包：${missing_pkgs[*]:-无}"

    if $INSTALL_DEPS && [ ${#missing_pkgs[@]} -gt 0 ]; then
      log "自动安装缺少的 apt 依赖..."
      sudo apt-get update || warn "apt-get update 失败，继续尝试安装"
      sudo apt-get install -y "${missing_pkgs[@]}" || die "apt 依赖安装失败"
    else
      die "请先安装依赖：sudo apt-get install -y ${missing_pkgs[*]:-<见上>}，或重新运行并加 --install-deps"
    fi
  else
    log "编译依赖检查通过"
  fi

  if command -v ffmpeg >/dev/null 2>&1; then
    local ffmpeg_encoders
    ffmpeg_encoders="$(ffmpeg -hide_banner -encoders 2>/dev/null || true)"
    if grep -q 'libx264' <<<"$ffmpeg_encoders"; then
      log "FFmpeg 检查通过（含 libx264）"
    else
      warn "FFmpeg 缺少 libx264 编码器，远程桌面可能一直停在“正在传输画面”"
      warn "请安装带 libx264 的 FFmpeg（本机 ffmpeg 包通常自带）"
    fi
  fi
}

# ---------- Rust ----------
install_rust() {
  local tmp url
  url="https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init"
  tmp="$(mktemp /tmp/rustup-init.XXXXXX)"
  log "下载 rustup-init..."
  if command -v curl >/dev/null 2>&1; then
    retry curl -fL --connect-timeout 20 --max-time 600 -o "$tmp" "$url" \
      || die "rustup-init 下载失败；可稍后重试，或手动安装 Rust 后加 --no-rust-install"
  else
    retry wget -O "$tmp" "$url" \
      || die "rustup-init 下载失败；可稍后重试，或手动安装 Rust 后加 --no-rust-install"
  fi
  chmod +x "$tmp"
  RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" \
  CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" \
    "$tmp" -y --profile minimal --default-toolchain stable --no-modify-path
  rm -f "$tmp"
}

ensure_rust() {
  export RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"
  export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
  export PATH="$CARGO_HOME/bin:$PATH"

  local need_install=false rust_ver major minor rest
  if ! command -v cargo >/dev/null 2>&1 || ! command -v rustc >/dev/null 2>&1; then
    need_install=true
  else
    rust_ver="$(rustc --version | awk '{print $2}')"
    major="${rust_ver%%.*}"
    rest="${rust_ver#*.}"
    minor="${rest%%.*}"
    if [ "$major" -lt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -lt 85 ]; }; then
      warn "Rust $rust_ver 版本过旧（要求 >= 1.85）"
      need_install=true
    fi
  fi

  if $need_install; then
    $NO_RUST_INSTALL && die "未找到可用的 Rust（>= 1.85），且已指定 --no-rust-install"
    log "安装/更新 Rust stable（rustup 会装到 ~/.cargo 和 ~/.rustup）"
    if command -v rustup >/dev/null 2>&1; then
      retry rustup update stable || die "rustup update stable 失败"
      rustup default stable >/dev/null
    else
      install_rust
    fi
    export PATH="$HOME/.cargo/bin:$PATH"
  fi

  command -v cargo >/dev/null 2>&1 || die "cargo 仍不可用"
  command -v rustc >/dev/null 2>&1 || die "rustc 仍不可用"
  log "Rust：$(rustc --version)"
}

# ---------- 源码 ----------
prepare_source() {
  if $CLEAN && [ -d "$SRC" ]; then
    log "--clean：删除已有源码目录 $SRC"
    rm -rf "$SRC"
  fi

  if [ ! -d "$SRC/.git" ]; then
    log "克隆源码：$REPO_URL"
    rm -rf "$SRC"
    retry git clone --depth 1 "$REPO_URL" "$SRC" || die "git clone 失败"
  fi

  log "获取 ref：$REF"
  retry git -C "$SRC" fetch --depth 1 origin "$REF" || die "git fetch 失败：$REF"
  git -C "$SRC" checkout --force --detach FETCH_HEAD
  # 保留 target 以复用编译缓存；清掉其它未跟踪文件，避免旧补丁残留。
  git -C "$SRC" clean -ffdx -e target >/dev/null
  if [ -f "$SRC/.gitmodules" ]; then
    git -C "$SRC" submodule update --init --recursive --depth 1 || warn "submodule 更新失败"
  fi

  git -C "$SRC" log -1 --format='源码提交：%h %ad %s' --date=short
}

# ---------- GLib 兼容补丁 ----------
apply_glib_compat() {
  local file="$SRC/c_engine/assist_window.c"
  [ -f "$file" ] || die "找不到 $file"

  if grep -q 'uu_g_memdup2' "$file" || grep -qE '^[[:space:]]*#[[:space:]]*define[[:space:]]+g_memdup2' "$file"; then
    log "源码已自带 g_memdup2 兼容处理，跳过"
    return 0
  fi
  if ! grep -q 'g_memdup2' "$file"; then
    log "源码不再使用 g_memdup2，跳过补丁"
    return 0
  fi

  log "应用 GLib < 2.68 的 g_memdup2 兼容补丁"
  python3 - "$file" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
block = '''
/* g_memdup2 arrived in GLib 2.68; older distros (e.g. Kylin V10, GLib 2.64) only have g_memdup. */
#if !GLIB_CHECK_VERSION(2, 68, 0)
static gpointer uu_g_memdup2(gconstpointer mem, gsize n) { return g_memdup(mem, (guint)n); }
#define g_memdup2 uu_g_memdup2
#endif
'''

for needle in ('#include "ui_theme.h"\n', '#include <gtk/gtk.h>\n'):
    if needle in text:
        text = text.replace(needle, needle + block, 1)
        break
else:
    raise SystemExit('找不到插入兼容补丁的位置')

path.write_text(text)
PY
}

# ---------- 编译 ----------
build_binary() {
  local glib_ver
  glib_ver="$(pkg-config --modversion glib-2.0 2>/dev/null || echo 0)"
  log "GLib 版本：$glib_ver"
  if version_lt "$glib_ver" "2.68"; then
    apply_glib_compat
  else
    log "GLib >= 2.68，无需 g_memdup2 兼容补丁"
  fi

  if [ -n "${XDG_SESSION_TYPE:-}" ] && [ "$XDG_SESSION_TYPE" = "wayland" ] && [ -z "$FEATURES" ]; then
    warn "当前是 Wayland 会话，但默认只编译 X11 后端；如需 Wayland 请加 --features wayland（GNOME/KDE 还需 portal）"
  fi

  log "开始编译（cargo build --release --locked ${FEATURES:+--features $FEATURES}）"
  cd "$SRC"
  local args=(--release --locked)
  if [ -n "$FEATURES" ]; then
    args+=(--features "$FEATURES")
  fi

  if ! cargo build "${args[@]}" 2>&1 | tee "$BUILD_LOG"; then
    die "编译失败，完整日志：$BUILD_LOG"
  fi

  [ -x "$SRC/target/release/uuremote-server" ] || die "编译结束但找不到 uuremote-server"
  log "编译成功：$SRC/target/release/uuremote-server"
}

# ---------- 兼容性校验 ----------
verify_binary() {
  local bin="$SRC/target/release/uuremote-server"
  local max_glibc sys_glibc

  max_glibc="$(objdump -T "$bin" | grep -o 'GLIBC_[0-9.]*' | sed 's/^GLIBC_//' | sort -Vu | tail -n1)"
  sys_glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
  [ -n "$sys_glibc" ] || sys_glibc="$(ldd --version | awk 'NR==1{print $NF}')"

  log "二进制最高需要 glibc：$max_glibc；本机 glibc：$sys_glibc"
  if version_gt "$max_glibc" "$sys_glibc"; then
    die "生成的二进制要求 glibc $max_glibc，高于本机 $sys_glibc，无法在本机运行"
  fi

  local ldd_out
  ldd_out="$(ldd "$bin" 2>&1 || true)"
  if grep -q 'not found' <<<"$ldd_out"; then
    grep 'not found' <<<"$ldd_out" || true
    die "存在无法解析的动态库"
  fi
  log "动态库与 glibc 兼容性检查通过"
}

# ---------- 打包 ----------
build_deb() {
  local script="$SRC/packaging/deb/build-deb.sh"
  local local_script="$SRC/packaging/deb/build-deb-kylin.sh"
  local version pkg_version arch

  [ -f "$script" ] || die "找不到上游打包脚本：$script"
  version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$SRC/Cargo.toml" | head -n1)"
  [ -n "$version" ] || die "无法从 Cargo.toml 读取版本号"
  pkg_version="${version}${SUFFIX}"

  # 上游描述声称包含 viewer，但默认构建只含被控端；能匹配就替换成本机说明。
  if grep -q 'Includes the experimental uuremote-viewer' "$script"; then
    sed \
      -e 's|^Description: Unofficial native Linux host for NetEase UU Remote$|Description: Unofficial native Linux host for NetEase UU Remote (Kylin local build)|' \
      -e 's|^ Lets the official NetEase UU Remote clients control this Linux desktop$| Lets the official NetEase UU Remote clients control this Linux desktop over X11.|' \
      -e 's|^ (X11, wlroots Wayland and GNOME/KDE Wayland through runtime plugins)\.$| Locally rebuilt for Kylin V10 SP1 (glibc 2.31); X11 host only.|' \
      -e 's|^ Includes the experimental uuremote-viewer\. Not affiliated with NetEase\.$| Not affiliated with NetEase.|' \
      "$script" > "$local_script"
    chmod +x "$local_script"
    script="$local_script"
  fi

  log "生成 deb：版本 $pkg_version"
  mkdir -p "$OUT_DIR"
  ( cd "$SRC" && sh "$script" "$pkg_version" target/release "$OUT_DIR" ) \
    || die "deb 打包失败"

  arch="$(dpkg --print-architecture)"
  DEB="$OUT_DIR/uu-remote-linux_${pkg_version}_${arch}.deb"
  if [ ! -f "$DEB" ]; then
    DEB="$(find "$OUT_DIR" -maxdepth 1 -name "uu-remote-linux_${pkg_version}_*.deb" -print -quit)"
  fi
  [ -n "${DEB:-}" ] && [ -f "$DEB" ] || die "打包结束但找不到 deb 文件"

  log "deb 已生成：$DEB"
  sha256sum "$DEB"
  dpkg-deb -f "$DEB" Package Version Architecture Depends
}

# ---------- 安装 ----------
install_deb() {
  if ! $INSTALL; then
    return 0
  fi

  log "安装 deb（需要 sudo）..."
  sudo apt-get install -y "$DEB" || die "deb 安装失败"

  if systemctl --user show-environment >/dev/null 2>&1; then
    log "启用用户服务 uuremote-native.service"
    systemctl --user daemon-reload
    systemctl --user enable uuremote-native.service
    # 重装同版本时 enable --now 不会重启进程，显式 restart 确保用上新二进制。
    systemctl --user restart uuremote-native.service
    systemctl --user --no-pager status uuremote-native.service | sed -n '1,8p' || true
  else
    warn "当前 shell 没有可用的用户 systemd 会话，跳过服务启用"
    warn "请在桌面终端执行：systemctl --user daemon-reload && systemctl --user enable --now uuremote-native.service"
  fi
}

# ---------- 主流程 ----------
DEB=""
check_dependencies
ensure_rust
prepare_source
build_binary
verify_binary
build_deb
install_deb

cat <<EOF

============================================================
完成
------------------------------------------------------------
deb 文件 : $DEB
源码目录 : $SRC
构建日志 : $BUILD_LOG
运行日志 : $RUN_LOG

下一步：
EOF

if $INSTALL; then
  cat <<EOF
  uuremote-server show          # 打开扫码登录窗口
  uuremote-server doctor        # 查看后端/编码器状态
  systemctl --user status uuremote-native.service
EOF
else
  cat <<EOF
  sudo apt install -y "$DEB"
  systemctl --user daemon-reload
  systemctl --user enable --now uuremote-native.service
  uuremote-server show
EOF
fi

cat <<'EOF'
============================================================
EOF
