#!/usr/bin/env bash
#
# 把 Mister Download Manager 官方 Linux x86_64 deb 重打包为银河麒麟 V10 SP1（glibc 2.31）可安装的 deb。
#
# 用法：
#   misterdownloadmanager-kylin-build.sh --deb <官方.deb> [--work-dir DIR] [--out-dir DIR]
#
# 为什么不能只改 Depends：
#   官方 deb 的二进制（Rust 构建）链接了 GLIBC_2.32/2.33/2.34/2.35 的符号，而
#   银河麒麟 V10 SP1 只有 glibc 2.31。即使把 Depends 里的 libc6 (>= 2.35) 删掉，
#   运行时 ld.so 仍会报 "version `GLIBC_2.34' not found"。
#
# 本脚本做四件事：
#   1. patchelf 加 DT_NEEDED libpthread.so.0 / libdl.so.2 / libmdmcompat.so；
#   2. 用 gen_verneed.py 把 GLIBC_2.32/2.33/2.34/2.35 符号版本改回 glibc 2.31 里
#      实际提供它们的旧版本，重造 .gnu.version_r 表，并改掉 stat 族符号名；
#   3. 用 mdmcompat.c 编译 libmdmcompat.so（用本机 __xstat/__fxstat/__fxstatat
#      实现 GLIBC_2.33 的 stat 族）；
#   4. 重写 DEBIAN/control（libc6 >= 2.31），版本号加 +kylin1。
#
# 依赖：dpkg-dev binutils patchelf python3 python3-pyelftools gcc libc6-dev
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEB=""
WORK_DIR=""
OUT_DIR=""
SUFFIX="+kylin1"

log() { printf '\033[1;34m[kylin-build]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：misterdownloadmanager-kylin-build.sh --deb <官方.deb> [--work-dir DIR] [--out-dir DIR] [--suffix +kylin1]

  --deb       上游官方 MisterDownloadManager-<ver>-linux-x86_64.deb
  --work-dir  工作目录（默认 mktemp）
  --out-dir   输出目录（默认 <work-dir>/dist）
  --suffix    包版本后缀（默认 +kylin1）
  -h, --help  显示本帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --deb)      DEB="${2:?--deb 缺少参数}"; shift 2 ;;
    --work-dir) WORK_DIR="${2:?--work-dir 缺少参数}"; shift 2 ;;
    --out-dir)  OUT_DIR="${2:?--out-dir 缺少参数}"; shift 2 ;;
    --suffix)   SUFFIX="${2:?--suffix 缺少参数}"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *) die "未知参数：$1" ;;
  esac
done

[ -n "$DEB" ] || { usage; die "未指定 --deb"; }
[ -f "$DEB" ] || die "deb 不存在：$DEB"

if [ -z "$WORK_DIR" ]; then
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mdm-kylin.XXXXXX")"
fi
mkdir -p "$WORK_DIR"
OUT_DIR="${OUT_DIR:-$WORK_DIR/dist}"
mkdir -p "$OUT_DIR"

for cmd in dpkg-deb dpkg patchelf objdump python3 gcc; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少命令：$cmd（请安装 dpkg-dev binutils patchelf python3 gcc）"
done
python3 -c 'import elftools' 2>/dev/null || die "缺少 python3 模块 pyelftools（python3-pyelftools）"

log "输入 deb：$DEB"
upstream_version="$(dpkg-deb -f "$DEB" Version)"
pkg_name="$(dpkg-deb -f "$DEB" Package)"
[ -n "$upstream_version" ] || die "无法读取输入 deb 的 Version"
[ -n "$pkg_name" ] || die "无法读取输入 deb 的 Package"
new_version="${upstream_version}${SUFFIX}"
log "上游：$pkg_name $upstream_version → 新版本 $new_version"

# ---------- 1. 解包官方 deb ----------
stage="$WORK_DIR/stage"
rm -rf "$stage"
mkdir -p "$stage"
dpkg-deb -x "$DEB" "$stage"
orig_ctrl="$WORK_DIR/orig-control"
rm -rf "$orig_ctrl"; mkdir -p "$orig_ctrl"
dpkg-deb -e "$DEB" "$orig_ctrl"

BINS=(
  usr/bin/misterdownloadmanager
  usr/bin/misterdownloadmanager-cli
  usr/bin/misterdownloadmanager-mcp
  usr/bin/misterdownloadmanager-nmhost
)

# 备份原始二进制（用于 gen_verneed.py 读取原始版本表；patchelf 之后会被搬乱）
orig_dir="$WORK_DIR/orig-bin"
rm -rf "$orig_dir"; mkdir -p "$orig_dir"

# ---------- 2. 编译 libmdmcompat.so ----------
compat_dir="$stage/usr/lib/misterdownloadmanager"
mkdir -p "$compat_dir"
log "编译 libmdmcompat.so"
gcc -shared -fPIC -O2 -Wno-deprecated-declarations \
  -o "$compat_dir/libmdmcompat.so" "$SCRIPT_DIR/mdmcompat.c"
chmod 755 "$compat_dir/libmdmcompat.so"

# ---------- 3. 逐二进制 patchelf + gen_verneed ----------
for rel in "${BINS[@]}"; do
  bin="$stage/$rel"
  [ -f "$bin" ] || die "包内缺少 $rel"
  cp -p "$bin" "$orig_dir/$(basename "$rel")"

  log "处理 $(basename "$rel")"
  patchelf --add-needed libpthread.so.0 "$bin"
  patchelf --add-needed libdl.so.2 "$bin"
  patchelf --add-needed libmdmcompat.so "$bin"
  patchelf --set-rpath '$ORIGIN/../lib/misterdownloadmanager' "$bin"
  python3 "$SCRIPT_DIR/gen_verneed.py" "$orig_dir/$(basename "$rel")" "$bin" >/dev/null
done

# ---------- 4. 重写 control ----------
orig_depends="$(dpkg-deb -f "$DEB" Depends)"
new_depends="$(printf '%s' "$orig_depends" \
  | sed -E 's/libc6[[:space:]]*\(>=[[:space:]]*[0-9]+(\.[0-9]+)*\)/libc6 (>= 2.31)/g')"
case "$new_depends" in
  *libc6*) ;;
  *) new_depends="libc6 (>= 2.31), $new_depends" ;;
esac
case ", $new_depends," in
  *", libstdc++6,"*) ;;
  *) new_depends="$new_depends, libstdc++6" ;;
esac
case ", $new_depends," in
  *", libgcc-s1,"*) ;;
  *) new_depends="$new_depends, libgcc-s1" ;;
esac

log "重写可能含旧的强制依赖：$new_depends"
python3 - "$orig_ctrl/control" "$WORK_DIR/control" "$pkg_name" "$new_version" "$new_depends" <<'PY'
import sys
src, dst, pkg, ver, depends = sys.argv[1:6]
lines = open(src, encoding='utf-8').read().splitlines()
out, i = [], 0
while i < len(lines):
    line = lines[i]
    if line.startswith('Package: '):
        out.append('Package: ' + pkg)
    elif line.startswith('Version: '):
        out.append('Version: ' + ver)
    elif line.startswith('Depends: '):
        out.append('Depends: ' + depends)
    elif line.startswith(' ') and out and out[-1].startswith('Depends: '):
        # 多行 Depends 续行：合并成一行
        i += 1
        while i < len(lines) and lines[i].startswith(' '):
            out[-1] += lines[i].strip()
            i += 1
        continue
    else:
        out.append(line)
    i += 1
# 说明是重打包
out.append(' .')
out.append(' Repacked for Kylin V10 SP1 (glibc 2.31): GLIBC 2.32-2.35 symbol versions are')
out.append(' downgraded and the stat-family imports are provided by libmdmcompat.so.')
open(dst, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
PY

# ---------- 5. 组装 DEBIAN ----------
rm -rf "$stage/DEBIAN"
mkdir -p "$stage/DEBIAN"
cp "$WORK_DIR/control" "$stage/DEBIAN/control"
# 保留上游的 prerem/postinst 等脚本（如果有）
for f in preinst postinst prerm postrm conffiles; do
  [ -f "$orig_ctrl/$f" ] && cp -p "$orig_ctrl/$f" "$stage/DEBIAN/$f"
done
chmod 644 "$stage/DEBIAN/control"

# ---------- 6. 打包 ----------
out_deb="$OUT_DIR/MisterDownloadManager-${new_version}-linux-x86_64-kylin.deb"
log "打包 $out_deb"
dpkg-deb --root-owner-group --build "$stage" "$out_deb" >/dev/null

# ---------- 7. 校验 ----------
log "校验产物"
bash "$SCRIPT_DIR/verify-deb.sh" "$out_deb" --max-glibc 2.31 --suffix "$SUFFIX"

log "完成：$out_deb"
ls -l "$out_deb"
