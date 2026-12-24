#!/usr/bin/env bash
#
# 校验 VLC Kylin 构建产物（7 个同名拆分包）的元数据、目录结构与运行库兼容性。
#
# 用法：
#   verify-vlc-debs.sh <dist-dir> [--version 3.0.21] [--revision 0kylin3] [--max-glibc 2.31]
#
# 退出码：0 = PASS；非 0 = FAIL（错误信息以 "FAIL: ..." 输出到 stderr）。
# 不访问网络，不修改输入文件。
#
# 重要：`ldd` 的结论只在目标 glibc 环境有效（ubuntu:20.04 容器或银河麒麟 V10 SP1 本机）。
#
set -Eeuo pipefail

DIST=""
VERSION="3.0.21"
REVISION="0kylin3"
MAX_GLIBC="2.31"
EXPECTED_PKGS=(vlc libvlc5 libvlccore9 libvlc-bin vlc-bin vlc-data vlc-plugin-base)

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ $# -ge 2 ] || fail "--version 缺少参数"
      VERSION="$2"
      shift 2
      ;;
    --revision)
      [ $# -ge 2 ] || fail "--revision 缺少参数"
      REVISION="$2"
      shift 2
      ;;
    --max-glibc)
      [ $# -ge 2 ] || fail "--max-glibc 缺少参数"
      MAX_GLIBC="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    --*)
      fail "未知参数：$1"
      ;;
    *)
      [ -z "$DIST" ] || fail "只能指定一个产物目录"
      DIST="$1"
      shift
      ;;
  esac
done

[ -n "$DIST" ] || fail "未指定产物目录（用法：verify-vlc-debs.sh <dist-dir> [--version 3.0.21] [--revision 0kylin3]）"
[ -d "$DIST" ] || fail "产物目录不存在：$DIST"
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "version 格式非法：$VERSION"
printf '%s' "$REVISION" | grep -Eq '^[0-9]+kylin[0-9]+$' || fail "revision 格式非法：$REVISION"

for cmd in dpkg-deb objdump ldd od; do
  command -v "$cmd" >/dev/null 2>&1 || fail "缺少命令：$cmd"
done

PKG_VERSION="${VERSION}-${REVISION}"
printf 'Package version: %s\n' "$PKG_VERSION"

# 1. 7 个包齐全，逐包检查元数据
for pkg in "${EXPECTED_PKGS[@]}"; do
  deb="$DIST/${pkg}_${PKG_VERSION}_amd64.deb"
  [ -f "$deb" ] || fail "缺少 deb：$(basename "$deb")"
  meta="$(dpkg-deb -f "$deb" 2>/dev/null)" || fail "dpkg-deb 无法读取：$deb"
  field() { printf '%s\n' "$meta" | sed -n "s/^$1:[[:space:]]*//p" | head -n1; }
  got_pkg="$(field Package)"
  got_ver="$(field Version)"
  got_arch="$(field Architecture)"
  got_dep="$(field Depends)"
  [ "$got_pkg" = "$pkg" ] || fail "$(basename "$deb") 的 Package 不符：$got_pkg"
  [ "$got_ver" = "$PKG_VERSION" ] || fail "$(basename "$deb") 的 Version 不符：$got_ver"
  [ "$got_arch" = "amd64" ] || fail "$(basename "$deb") 的 Architecture 不符：$got_arch"
  if [ "$pkg" = "vlc" ]; then
    printf '%s' "$got_dep" | grep -Fq "vlc-bin (= ${PKG_VERSION})" \
      || fail "vlc 元包缺少依赖：vlc-bin (= ${PKG_VERSION})"
    printf '%s' "$got_dep" | grep -Fq "vlc-plugin-base (= ${PKG_VERSION})" \
      || fail "vlc 元包缺少依赖：vlc-plugin-base (= ${PKG_VERSION})"
  fi
  if [ "$pkg" = "vlc-bin" ]; then
    printf '%s\n' "$meta" | grep -Eq '^Provides:.*\bvlc\b' \
      || fail "vlc-bin 缺少 Provides: vlc"
  fi
  printf '  OK %s (%s)\n' "$pkg" "$(du -h "$deb" | cut -f1)"
done

# 2. 合并解包，检查目录结构
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
stage="$tmp/stage"
mkdir -p "$stage"
for pkg in "${EXPECTED_PKGS[@]}"; do
  dpkg-deb -x "$DIST/${pkg}_${PKG_VERSION}_amd64.deb" "$stage" || fail "解包失败：$pkg"
done

libdir="$stage/usr/lib/x86_64-linux-gnu"
[ -x "$stage/usr/bin/vlc" ] || fail "缺少可执行文件 /usr/bin/vlc"
[ -x "$stage/usr/bin/vlc-cache-gen" ] || fail "缺少可执行文件 /usr/bin/vlc-cache-gen"
compgen -G "$libdir/libvlccore.so.9*" >/dev/null || fail "缺少 libvlccore.so.9"
compgen -G "$libdir/libvlc.so.5*" >/dev/null || fail "缺少 libvlc.so.5"
[ -d "$libdir/vlc/lua" ] || fail "缺少 /usr/lib/x86_64-linux-gnu/vlc/lua"
[ -d "$libdir/vlc/plugins" ] || fail "缺少插件目录 /usr/lib/x86_64-linux-gnu/vlc/plugins"
[ ! -d "$stage/usr/lib/vlc/plugins" ] || fail "插件被装到了错误路径 /usr/lib/vlc/plugins"

plugin_count="$(find "$libdir/vlc/plugins" -name '*.so' -type f | wc -l | tr -d ' ')"
printf 'plugins: %s\n' "$plugin_count"
[ "$plugin_count" -gt 100 ] || fail "插件数量异常：$plugin_count（期望 100+）"

# 3. ELF 运行库与 glibc 符号上限检查
elf_count=0
missing=0
max_glibc="$MAX_GLIBC"
while IFS= read -r -d '' f; do
  [ -L "$f" ] && continue
  magic="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
  [ "$magic" = "7f454c46" ] || continue
  elf_count=$((elf_count + 1))

  ldd_out="$(LD_LIBRARY_PATH="$libdir:$libdir/vlc" ldd "$f" 2>&1 || true)"
  if printf '%s\n' "$ldd_out" | grep -q 'not found'; then
    printf '%s\n' "$ldd_out" | grep 'not found' >&2 || true
    missing=$((missing + 1))
  fi

  glibc_ver="$(objdump -T "$f" 2>/dev/null \
    | grep -oE 'GLIBC_[0-9][0-9.]*' | sed 's/^GLIBC_//' | sort -V | tail -n1 || true)"
  if [ -n "$glibc_ver" ] && [ "$(printf '%s\n%s\n' "$glibc_ver" "$max_glibc" | sort -V | tail -n1)" != "$max_glibc" ]; then
    max_glibc="$glibc_ver"
  fi
done < <(find "$stage" -type f -print0)
printf 'ELF files: %s, ldd not found: %s, max GLIBC: %s\n' "$elf_count" "$missing" "$max_glibc"

[ "$missing" -eq 0 ] || fail "存在无法解析的动态库（$missing 个 ELF）"
if [ "$(printf '%s\n%s\n' "$max_glibc" "$MAX_GLIBC" | sort -V | tail -n1)" != "$MAX_GLIBC" ]; then
  fail "二进制最高需要 GLIBC $max_glibc，超过上限 $MAX_GLIBC"
fi

printf 'PASS: %s (VLC %s)\n' "$DIST" "$PKG_VERSION"
