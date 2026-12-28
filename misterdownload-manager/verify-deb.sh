#!/usr/bin/env bash
#
# 校验 Mister Download Manager 麒麟重打包 deb 的元数据、内容与运行库兼容性。
#
# 用法：
#   verify-deb.sh <deb> [--max-glibc 2.31] [--suffix +kylin1]
#
# 退出码：0 = PASS；非 0 = FAIL（错误信息以 "FAIL: ..." 输出到 stderr）。
# 不访问网络，不修改输入文件。
#
# 重要：`ldd` 的结论只在目标 glibc 环境有效。必须在 ubuntu:20.04 容器（glibc 2.31）
# 或银河麒麟 V10 SP1 本机上运行本脚本；不要在 ubuntu-22.04 runner 宿主机上直接跑，
# 并把结果当作 2.31 兼容性结论。
#
set -Eeuo pipefail

MAX_GLIBC="2.31"
SUFFIX="+kylin1"
DEB=""

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --max-glibc)
      [ $# -ge 2 ] || fail "--max-glibc 缺少参数"
      MAX_GLIBC="$2"
      shift 2
      ;;
    --suffix)
      [ $# -ge 2 ] || fail "--suffix 缺少参数"
      SUFFIX="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    --*)
      fail "未知参数：$1"
      ;;
    *)
      [ -z "$DEB" ] || fail "只能指定一个 deb 文件"
      DEB="$1"
      shift
      ;;
  esac
done

[ -n "$DEB" ] || fail "未指定 deb 文件（用法：verify-deb.sh <deb> [--max-glibc 2.31] [--suffix +kylin1]）"
[ -f "$DEB" ] || fail "deb 文件不存在：$DEB"

for cmd in dpkg-deb objdump ldd; do
  command -v "$cmd" >/dev/null 2>&1 || fail "缺少命令：$cmd"
done

# 1. dpkg-deb -f 可读
meta="$(dpkg-deb -f "$DEB" 2>/dev/null)" || fail "dpkg-deb 无法读取：$DEB"
[ -n "$meta" ] || fail "dpkg-deb 元数据为空：$DEB"

field() {
  printf '%s\n' "$meta" | sed -n "s/^$1:[[:space:]]*//p" | head -n1
}

pkg="$(field Package)"
arch="$(field Architecture)"
version="$(field Version)"
depends="$(field Depends)"

# 2. 元数据
[ "$pkg" = "misterdownloadmanager" ] || fail "Package 不符：$pkg（期望 misterdownloadmanager）"
[ "$arch" = "amd64" ] || fail "Architecture 不符：$arch（期望 amd64）"
printf 'Version: %s\n' "$version"
printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+' \
  || fail "Version 格式不符：$version"
if [ -n "$SUFFIX" ]; then
  case "$version" in
    *"$SUFFIX") ;;
    *) fail "Version 未以 $SUFFIX 结尾：$version" ;;
  esac
fi

# 3. 包内容
contents="$(dpkg-deb -c "$DEB" 2>/dev/null)" || fail "dpkg-deb -c 失败：$DEB"
for f in \
  usr/bin/misterdownloadmanager \
  usr/bin/misterdownloadmanager-cli \
  usr/bin/misterdownloadmanager-mcp \
  usr/bin/misterdownloadmanager-nmhost \
  usr/lib/misterdownloadmanager/libmdmcompat.so \
  usr/share/applications/misterdownloadmanager.desktop; do
  printf '%s\n' "$contents" | grep -Eq "$f$" || fail "包内缺少 $f"
done

# 4. Depends 中的 libc6 约束
libc_req="$(printf '%s\n' "$depends" | grep -oE 'libc6[[:space:]]*\(>=[[:space:]]*[0-9]+(\.[0-9]+)*\)' | head -n1 || true)"
if [ -n "$libc_req" ]; then
  libc_ver="$(printf '%s' "$libc_req" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1)"
  printf 'Depends libc6: >= %s\n' "$libc_ver"
  if [ "$(printf '%s\n%s\n' "$libc_ver" "$MAX_GLIBC" | sort -V | tail -n1)" != "$MAX_GLIBC" ]; then
    fail "Depends libc6 (>= $libc_ver) 超过上限 $MAX_GLIBC"
  fi
else
  printf 'Depends libc6: (无版本约束)\n'
fi

# 5. 解包检查二进制
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
dpkg-deb -x "$DEB" "$tmp" || fail "dpkg-deb -x 解包失败"

for bin in \
  "$tmp/usr/bin/misterdownloadmanager" \
  "$tmp/usr/bin/misterdownloadmanager-cli" \
  "$tmp/usr/bin/misterdownloadmanager-mcp" \
  "$tmp/usr/bin/misterdownloadmanager-nmhost"; do
  [ -f "$bin" ] || fail "解包后找不到 $bin"
  max_glibc="$(objdump -T "$bin" | grep -oE 'GLIBC_[0-9][0-9.]*' | sed 's/^GLIBC_//' | sort -V | tail -n1 || true)"
  [ -n "$max_glibc" ] || fail "无法从 objdump -T 提取 GLIBC 版本符号（$(basename "$bin")）"
  printf 'max GLIBC (%s): %s\n' "$(basename "$bin")" "$max_glibc"
  if [ "$(printf '%s\n%s\n' "$max_glibc" "$MAX_GLIBC" | sort -V | tail -n1)" != "$MAX_GLIBC" ]; then
    fail "二进制 $(basename "$bin") 最高需要 GLIBC $max_glibc，超过上限 $MAX_GLIBC"
  fi
  ldd_out="$(ldd "$bin" 2>&1 || true)"
  missing="$(printf '%s\n' "$ldd_out" | grep 'not found' || true)"
  if [ -n "$missing" ]; then
    printf '%s\n' "$missing" >&2
    count="$(printf '%s\n' "$missing" | wc -l | tr -d ' ')"
    printf 'ldd not found (%s): %s\n' "$(basename "$bin")" "$count"
    fail "存在无法解析的动态库（$(basename "$bin")，${count} 个）"
  fi
done

printf 'PASS: %s\n' "$DEB"
