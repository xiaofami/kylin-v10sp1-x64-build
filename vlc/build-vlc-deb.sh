#!/bin/bash
# =============================================================================
# build-vlc-deb.sh —— 从 VLC 官方源码构建银河麒麟 V10 SP1 可用的 deb 包
#
# 用法：
#   ./build-vlc-deb.sh                 # 默认构建 3.0.21 → 3.0.21-0kylin3
#   VLC_VERSION=3.0.23 ./build-vlc-deb.sh
#   JOBS=8 ./build-vlc-deb.sh          # 限制并行编译数
#   WORK=/path WORK=... DIST=... ./build-vlc-deb.sh  # 自定义工作/输出目录
#
# 产物：$DIST/*.deb  （默认 ./dist/，7 个同名包，apt 走升级路径，不卸载任何东西）
#
# 设计说明：
#   - 分阶段执行，每阶段留 stamp 文件，中断后重跑会跳过已完成阶段。
#     想重来就 rm -rf 工作目录。
#   - 有 root 且系统可写时，用 apt 装构建依赖（快、稳）。
#   - 没有 root / 系统只读（沙箱）时，自动降级为「把所有 -dev 包解到本地
#     sysroot」的方式，通过 PKG_CONFIG_SYSROOT_DIR 让 configure 认这套路径。
#   - CI 容器里会显式传入 WORK / DIST（例如 /workspace/work-vlc、/workspace/dist-vlc）。
# =============================================================================
set -uo pipefail

VLC_VERSION="${VLC_VERSION:-3.0.21}"
PKG_REVISION="${PKG_REVISION:-0kylin3}"
JOBS="${JOBS:-$(nproc)}"
WORK="${WORK:-$HOME/vlc-build-work}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_VERSION="${PKG_VERSION:-${VLC_VERSION}-${PKG_REVISION}}"

SRC="$WORK/src"
SYSROOT="$WORK/sysroot"
DEBS="$WORK/debs"
BUILD="$WORK/build"
STAGE="$WORK/stage"
DIST="${DIST:-$SCRIPT_DIR/dist}"
LOGS="$WORK/logs"
QT_BIN="$WORK/qtbin"

# 国内镜像（源码）
VLC_MIRROR="${VLC_MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/videolan-ftp/vlc}"

# ------------------------------------------------------------------ 工具函数
msg()  { printf '\033[1;36m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[失败]\033[0m %s\n' "$*" >&2; exit 1; }
stamp() { touch "$WORK/.$1"; }
done_() { [ -f "$WORK/.$1" ]; }

have_root() {
    # 真正的 root：能写 /usr 才行。容器里 uid=0 但系统只读也是白搭
    [ "$(id -u)" = "0" ] && touch /usr/local/.wtest 2>/dev/null && rm -f /usr/local/.wtest
}

# ------------------------------------------------------------------ 0. 环境
phase_env() {
    msg "阶段 0/7：环境检查"
    mkdir -p "$WORK" "$SRC" "$DEBS" "$BUILD" "$STAGE" "$DIST" "$LOGS"
    # TMPDIR 必须指到大盘：/tmp 常见是 10M tmpfs，xz 压缩会写炸
    export TMPDIR="$WORK/tmp"
    mkdir -p "$TMPDIR"

    for c in gcc g++ make pkg-config tar xz curl; do
        command -v "$c" >/dev/null || die "缺少命令: $c（请先安装 build-essential 等）"
    done

    local avail
    avail=$(df -Pk "$HOME" | awk 'NR==2{print $4}')
    [ "${avail:-0}" -lt 3000000 ] && warn "工作目录所在分区可用空间不足 3GB，可能中途失败"

    if have_root; then
        msg "检测到可用的 root 权限 —— 将用 apt 安装构建依赖"
        export USE_SYSROOT=0
    else
        msg "无 root / 系统只读 —— 将把所有开发包解到本地 sysroot（$SYSROOT）"
        export USE_SYSROOT=1
    fi
    msg "工作目录: $WORK   并行度: $JOBS"
    stamp env
}

# ------------------------------------------------------------------ 1. 源码
phase_source() {
    msg "阶段 1/7：下载 VLC $VLC_VERSION 源码"
    local tarball="vlc-$VLC_VERSION.tar.xz"
    cd "$SRC" || die "无法进入 $SRC"
    if [ ! -f "$tarball" ]; then
        msg "从 $VLC_MIRROR 下载 $tarball"
        curl -# -L -o "$tarball.part" --max-time 900 "$VLC_MIRROR/$VLC_VERSION/$tarball" \
            || die "下载失败。检查版本号是否存在：$VLC_MIRROR/$VLC_VERSION/"
        mv "$tarball.part" "$tarball"
    fi
    if [ ! -d "vlc-$VLC_VERSION" ]; then
        msg "解压（不要用 /tmp）"
        tar -xf "$tarball" -C "$SRC" || die "解压失败"
    fi
    [ -x "vlc-$VLC_VERSION/configure" ] || die "源码里没有 configure，tarball 可能损坏"
    stamp source
}

# ------------------------------------------------------------------ 2. 依赖
# 这些是实测能编出完整功能的清单（含 GUI、ffmpeg、xcb、alsa、常用 codec）
DEPS_CORE="
build-essential libtool libtool-bin autoconf automake pkg-config patch bison flex gettext
qtbase5-dev qtbase5-dev-tools libqt5svg5-dev libqt5x11extras5-dev qttools5-dev-tools
libavcodec-dev libavformat-dev libavutil-dev libswscale-dev
libx11-dev libxcb1-dev libxext-dev libxinerama-dev libxpm-dev libxkbcommon-dev
libxcb-shm0-dev libxcb-composite0-dev libxcb-xv0-dev libxcb-keysyms1-dev libxcb-randr0-dev
libgl1-mesa-dev libegl1-mesa-dev libgles2-mesa-dev
libdbus-1-dev libgnutls28-dev libgcrypt20-dev zlib1g-dev libxml2-dev libarchive-dev
libasound2-dev libudev-dev liblua5.2-dev liblua5.3-dev lua5.3 liba52-0.7.4-dev
libfreetype6-dev libfontconfig1-dev libfribidi-dev libharfbuzz-dev libpng-dev libjpeg-dev
libcairo2-dev librsvg2-dev libass-dev
libflac-dev libvorbis-dev libogg-dev libopus-dev libspeex-dev libtheora-dev
libx264-dev libx265-dev libvpx-dev
libmad0-dev libmpg123-dev libfaad-dev libdvdread-dev libdvdnav-dev libbluray-dev
libebml-dev libmatroska-dev libtag1-dev liblua5.3-dev
libzvbi-dev libdvbpsi-dev libmodplug-dev libupnp-dev libnfs-dev libssh2-1-dev
libsmbclient-dev libmtp-dev libsecret-1-dev libnotify-dev libwayland-dev wayland-protocols
"
# 这几个在麒麟源里有版本冲突（libpulse-dev 要求 libpulse0 精确等于旧版本），
# 装不上就算了，configure 会自动关掉对应模块，不影响播放
DEPS_OPTIONAL="libpulse-dev libsdl2-dev libsdl-image1.2-dev"

phase_deps_apt() {
    msg "阶段 2/7：用 apt 安装构建依赖"
    apt-get update >"$LOGS/apt-update.log" 2>&1 || warn "apt-get update 有报错，继续尝试"
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $DEPS_CORE \
        >"$LOGS/apt-core.log" 2>&1 \
        || die "核心依赖安装失败，见 $LOGS/apt-core.log（多半是某个包与已装版本冲突，可逐个 apt install 定位）"
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $DEPS_OPTIONAL \
        >"$LOGS/apt-optional.log" 2>&1 \
        || warn "可选依赖（pulse/sdl）未装全，相关插件会被自动禁用，不影响使用"
    stamp deps
}

phase_deps_sysroot() {
    msg "阶段 2/7：把开发包解到本地 sysroot（无 root 模式）"
    local pkgs="$DEPS_CORE $DEPS_OPTIONAL"
    # apt-cache show 读的是本地索引，不需要 root
    python3 - "$DEBS" $pkgs <<'PY' || die "依赖解析失败"
import os, re, subprocess, sys
debs = sys.argv[1]; pkgs = sys.argv[2:]
os.makedirs(debs, exist_ok=True)
def installed(p):
    r = subprocess.run(["dpkg-query","-W","-f=${Status}\n",p],capture_output=True,text=True)
    # 注意：未装过的包也会返回 0，且内容含 "not-installed" 字样，
    # 直接用 "installed" in 输出会把它们误判成已装
    return r.returncode == 0 and r.stdout.strip().endswith("ok installed")
def info(p):
    r = subprocess.run(["apt-cache","show",p],capture_output=True,text=True)
    if r.returncode != 0: return None
    deps, fn = [], None
    for line in r.stdout.splitlines():
        if line.startswith(("Depends:","Pre-Depends:")):
            for x in line.split(":",1)[1].split(","):
                m = re.match(r"\s*([\w.+\-]+)", x)
                if m: deps.append(m.group(1))
        elif line.startswith("Filename:"):
            fn = line.split(":",1)[1].strip()
    return deps, fn
seen, queue, missing = set(), [], []
for p in pkgs:
    if p not in seen: seen.add(p); queue.append(p)
while queue:
    p = queue.pop(0)
    if installed(p): continue
    i = info(p)
    if not i: missing.append(p); continue
    deps, fn = i
    if fn:
        out = os.path.join(debs, os.path.basename(fn))
        if not os.path.exists(out):
            # 不装只下：-o APT::Sandbox::User= 才能绕过 apt 的降权失败
            r = subprocess.run(["apt-get","download","-o","APT::Sandbox::User=",p],
                               cwd=debs, capture_output=True, text=True)
            if r.returncode != 0: missing.append(p); continue
    for d in deps:
        if d not in seen: seen.add(d); queue.append(d)
if missing: print("无法解析/下载:", " ".join(missing), file=sys.stderr)
PY
    local n; n=$(find "$DEBS" -name "*.deb" | wc -l)
    msg "已下载 $n 个包，解压到 sysroot"
    for f in "$DEBS"/*.deb; do dpkg -x "$f" "$SYSROOT" 2>/dev/null; done

    # 关键：-dev 包里的 .so 是指向运行时库的软链，目标不在这里 → 悬空。
    # 不修的话链接器会退回静态库 .a，报 "relocation R_X86_64_PC32 ... -fPIC"
    msg "修复悬空符号链接"
    local fixed=0
    while IFS= read -r l; do
        local t; t=$(readlink "$l")
        case "$t" in /*) ;; *) t="$(dirname "$l")/$t";; esac
        [ -e "$t" ] && continue
        local b real
        b=$(basename "$t")
        real=$(ls /usr/lib/x86_64-linux-gnu/"$b" /lib/x86_64-linux-gnu/"$b" 2>/dev/null | head -1)
        [ -n "$real" ] && { ln -sfn "$real" "$l"; fixed=$((fixed+1)); }
    done < <(find "$SYSROOT" -name "*.so" -type l)
    msg "修好 $fixed 个链接"

    # Qt 的 moc/uic/rcc 必须是 sysroot 里真正的二进制，
    # 系统 /usr/bin/moc 往往只是 qtchooser 空壳（后端缺失，一跑就报错）
    if [ ! -x "$QT_BIN/moc" ]; then
        mkdir -p "$QT_BIN"
        for t in moc uic rcc qmake lrelease lupdate lconvert; do
            [ -f "$SYSROOT/usr/lib/qt5/bin/$t" ] && ln -sfn "$SYSROOT/usr/lib/qt5/bin/$t" "$QT_BIN/$t"
        done
    fi
    [ -x "$QT_BIN/moc" ] && msg "Qt 工具: $("$QT_BIN/moc" --version 2>&1 | head -1)" || warn "没找到 moc，Qt 界面可能编译不出来"
    stamp deps
}

phase_deps() {
    if [ "${USE_SYSROOT:-1}" = "0" ]; then phase_deps_apt; else phase_deps_sysroot; fi
}

# ------------------------------------------------------------------ 3. configure
phase_configure() {
    msg "阶段 3/7：configure"
    cd "$SRC/vlc-$VLC_VERSION" || die "源码目录不存在"

    export TMPDIR="$WORK/tmp"
    if [ "${USE_SYSROOT:-1}" = "1" ]; then
        export PKG_CONFIG_PATH="$SYSROOT/usr/lib/x86_64-linux-gnu/pkgconfig:$SYSROOT/usr/share/pkgconfig"
        export PKG_CONFIG_LIBDIR="$PKG_CONFIG_PATH"
        export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
        export PATH="$QT_BIN:$PATH"
        export CPPFLAGS="-I$SYSROOT/usr/include -I$SYSROOT/usr/include/x86_64-linux-gnu"
        export CFLAGS="-O2 $CPPFLAGS"
        export CXXFLAGS="$CFLAGS"
        export LDFLAGS="-L$SYSROOT/usr/lib/x86_64-linux-gnu -Wl,-rpath-link,$SYSROOT/usr/lib/x86_64-linux-gnu"
    fi

    # 【坑 1】configure 的 ssize_t 检测在某些 glibc/编译器组合上会误判，
    # 误判后它会 #define ssize_t int，导致之后**所有**头文件与函数检测连锁失败
    # （asprintf / C++11 / fontconfig 全变成 undef），编译时报
    # "declaration of 'int vasprintf(...) throw ()' has a different exception specifier"。
    # 直接把那一行改成已知正确的结论，比跟 autoconf 的缓存机制搏斗可靠。
    if grep -q 'ac_fn_c_check_type "\$LINENO" "ssize_t"' configure 2>/dev/null; then
        msg "修正 configure 里 ssize_t 的误判（已知坑）"
        sed -i 's|^ ac_fn_c_check_type "\$LINENO" "ssize_t" "ac_cv_type_ssize_t" "\$ac_includes_default"| ac_cv_type_ssize_t=yes|' configure
    fi

    if ! ./configure --prefix=/usr --sysconfdir=/etc --localstatedir=/var \
            --disable-libplacebo --disable-pulse --disable-a52 \
            >"$LOGS/configure.log" 2>&1; then
        # 【坑 2】configure 末尾调用 config.status 时工作目录可能跑偏，
        # 报 "cannot find input file: `Makefile.in'"。此时 config.status 内容是对的，
        # 手动执行一遍即可（它在源码目录里，能找到 Makefile.in）。
        if grep -q "config.status:" "$LOGS/configure.log"; then
            warn "configure 在生成 Makefile 阶段出错，手动执行 config.status"
            sh ./config.status >>"$LOGS/configure.log" 2>&1 \
                || die "config.status 也失败了，看 $LOGS/configure.log"
        else
            grep -E "^(configure: error|配置失败)" "$LOGS/configure.log" | tail -5
            die "configure 失败，详见 $LOGS/configure.log"
        fi
    fi
    [ -f Makefile ] || die "没有生成 Makefile"

    # 自检：这些宏为空说明连锁误判没修干净，硬编下去也是白费
    local bad=0
    for m in HAVE_LIBAVCODEC_AVCODEC_H HAVE_LIBAVFORMAT_AVFORMAT_H HAVE_CXX11; do
        grep -q "^#define $m " config.h || { warn "config.h 缺少 $m（可能是检测误判）"; bad=1; }
    done
    [ "$bad" = "1" ] && warn "继续编译，但 ffmpeg/C++ 功能可能缺失"

    # Qt 工具路径：configure 可能从缓存里拿到 /usr/bin/moc（空壳），改所有 Makefile
    if [ "${USE_SYSROOT:-1}" = "1" ]; then
        local f
        for f in $(find . -name Makefile -type f 2>/dev/null); do
            sed -i "s|/usr/bin/moc|$QT_BIN/moc|g; s|/usr/bin/rcc|$QT_BIN/rcc|g; s|/usr/bin/uic|$QT_BIN/uic|g" "$f"
        done
    fi
    msg "configure 完成（$(grep -c '^#define' config.h) 个特性宏）"
    stamp configure
}

# ------------------------------------------------------------------ 4. 编译
phase_make() {
    msg "阶段 4/7：编译（-j$JOBS，视机器性能约 10~40 分钟）"
    cd "$SRC/vlc-$VLC_VERSION" || die "源码目录不存在"
    export TMPDIR="$WORK/tmp"
    # -k：一次跑完所有能编的，把缺库错误一次性收集出来，比反复重试省时间
    make -k -j"$JOBS" >"$LOGS/make.log" 2>&1
    local rc=$?
    if [ $rc -ne 0 ]; then
        local miss
        miss=$(grep -oE "cannot find -l[a-zA-Z0-9_.+-]+" "$LOGS/make.log" | sed 's/cannot find //' | sort -u)
        if [ -n "$miss" ]; then
            die "链接时缺少库：$(echo "$miss" | tr '\n' ' ') —— 请补装对应的 -dev 包后重跑"
        fi
        grep -E "error:" "$LOGS/make.log" | head -5
        die "编译失败，详见 $LOGS/make.log"
    fi
    [ -x bin/.libs/vlc ] || die "没生成 bin/.libs/vlc"
    msg "编译完成，模块数：$(find modules -name '*.so' -path '*/.libs/*' | wc -l)"
    stamp make
}

# ------------------------------------------------------------------ 5. 安装
phase_install() {
    msg "阶段 5/7：安装到暂存目录并整理布局"
    cd "$SRC/vlc-$VLC_VERSION" || die "源码目录不存在"
    export TMPDIR="$WORK/tmp"
    rm -rf "$STAGE"; mkdir -p "$STAGE"

    # 【坑 5】容器里若缺 gettext，configure 会把 MSGFMT 设为空操作 ":"，
    # share/Makefile 的 "vlc.appdata.xml: vlc.appdata.xml.in" 规则静默返回 0
    # 却不产出文件，随后 install-appdataDATA 找不到 ./vlc.appdata.xml 而中断，
    # 导致 src/modules/lib/bin 全部没安装。这里直接兜底补一份生成物。
    local sdir="$SRC/vlc-$VLC_VERSION/share"
    if [ ! -f "$sdir/vlc.appdata.xml" ] && [ -f "$sdir/vlc.appdata.xml.in" ]; then
        cp -f "$sdir/vlc.appdata.xml.in" "$sdir/vlc.appdata.xml"
        msg "手工生成 share/vlc.appdata.xml（无 msgfmt 兜底）"
    fi

    # 【坑 3】make install 有两个必挂点：
    #  a) libtool 在 DESTDIR 下 relink 模块，带 -z defs 会失败
    #  b) plugins.dat 规则要扫源码树的 modules/，而 .so 还在 .libs 子目录里，扫不到
    # 跳过 plugins.dat，并用 -k 让单点失败不阻塞后续子目录的安装
    if ! make -k install DESTDIR="$STAGE" -o ../modules/plugins.dat >"$LOGS/install.log" 2>&1; then
        warn "make install 返回非 0，日志尾部："
        tail -40 "$LOGS/install.log" | sed 's/^/    /'
    fi
    if [ ! -x "$STAGE/usr/bin/vlc" ]; then
        warn "make install 未完整执行，改为手工补齐可执行文件"
        mkdir -p "$STAGE/usr/bin"
        cp -a bin/.libs/vlc "$STAGE/usr/bin/"
        cp -a bin/.libs/vlc-cache-gen "$STAGE/usr/bin/" 2>/dev/null
        ( cd "$STAGE/usr/bin" && for a in cvlc rvlc qvlc nvlc; do ln -sfn vlc "$a"; done )
    fi

    # 【坑 4·最容易翻车】vlc 运行时靠 /proc/self/maps 反推自己的路径：
    #   libdir = <libvlccore 所在目录>/vlc ，插件 = libdir/plugins
    # 所以库在 usr/lib/x86_64-linux-gnu 时，插件必须在
    # usr/lib/x86_64-linux-gnu/vlc/plugins —— 而不是 make install 默认的 usr/lib/vlc。
    # 放错的表现：插件一个都加载不了、-vvv 连日志都不打（logger 本身是插件）。
    msg "修正运行时路径布局（multiarch）"
    local ma="$STAGE/usr/lib/x86_64-linux-gnu"
    mkdir -p "$ma"
    mv "$STAGE"/usr/lib/libvlc.so.5* "$ma"/ 2>/dev/null
    mv "$STAGE"/usr/lib/libvlccore.so.9* "$ma"/ 2>/dev/null
    if [ -d "$STAGE/usr/lib/vlc" ]; then
        mkdir -p "$ma/vlc"
        mv "$STAGE/usr/lib/vlc"/* "$ma/vlc"/ 2>/dev/null
        rmdir "$STAGE/usr/lib/vlc" 2>/dev/null
    fi
    rm -f "$ma/vlc/libcompat.a" 2>/dev/null

    # vlc-cache-gen 原生被 make install 装到 $(vlclibdir)（即 $ma/vlc/），
    # 但发行版布局与 postinst / 校验脚本都期望它在 /usr/bin。
    # make install 完整成功时 /usr/bin 下不会有它，这里统一补齐并清理原位置。
    if [ ! -x "$STAGE/usr/bin/vlc-cache-gen" ]; then
        local gen=""
        for gen in "$ma/vlc/vlc-cache-gen" "$STAGE/usr/lib/vlc/vlc-cache-gen" "$SRC/vlc-$VLC_VERSION/bin/.libs/vlc-cache-gen"; do
            if [ -x "$gen" ]; then
                mkdir -p "$STAGE/usr/bin"
                cp -a "$gen" "$STAGE/usr/bin/vlc-cache-gen"
                msg "将 vlc-cache-gen 安装到 /usr/bin（来源：${gen#$STAGE}）"
                break
            fi
        done
    fi
    rm -f "$ma/vlc/vlc-cache-gen" 2>/dev/null

    # 安装完整性检查（基于最终布局）：缺关键文件就别继续拆包，免得打出空包
    local missing=""
    [ -x "$STAGE/usr/bin/vlc" ] || missing="$missing /usr/bin/vlc"
    [ -x "$STAGE/usr/bin/vlc-cache-gen" ] || missing="$missing /usr/bin/vlc-cache-gen"
    compgen -G "$ma/libvlccore.so.9*" >/dev/null || missing="$missing libvlccore.so.9"
    compgen -G "$ma/libvlc.so.5*" >/dev/null || missing="$missing libvlc.so.5"
    [ -d "$ma/vlc/plugins" ] || missing="$missing vlc/plugins"
    [ -d "$ma/vlc/lua" ] || missing="$missing vlc/lua"
    [ -z "$missing" ] || die "暂存目录缺少关键产物：$missing（详见 $LOGS/install.log）"

    # 重新生成插件缓存（此时路径已正确）
    if [ -x "$STAGE/usr/bin/vlc-cache-gen" ] && [ -d "$ma/vlc/plugins" ]; then
        LD_LIBRARY_PATH="$ma" "$STAGE/usr/bin/vlc-cache-gen" "$ma/vlc/plugins" >/dev/null 2>&1 \
            && msg "插件缓存已生成" || warn "插件缓存生成失败（不影响使用，首次启动会自动扫描）"
    fi

    # 清掉开发文件
    rm -rf "$STAGE/usr/lib/pkgconfig" "$STAGE/usr/include"
    find "$STAGE" -name "*.la" -delete 2>/dev/null

    msg "暂存目录大小：$(du -sh "$STAGE" | cut -f1)"
    stamp install
}

# ------------------------------------------------------------------ 6. 拆包
phase_pack() {
    msg "阶段 6/7：拆成与发行版同名的 deb 包"
    [ -f "$SCRIPT_DIR/pack_debs.py" ] || die "缺少 pack_debs.py（应与本脚本同目录）"
    if ! python3 "$SCRIPT_DIR/pack_debs.py" --stage "$STAGE" --version "$PKG_VERSION" --outdir "$DIST"; then
        # 退出码非 0 但产物齐全也算成功：清理临时目录失败不该让整个构建失败
        local n; n=$(ls "$DIST"/*.deb 2>/dev/null | wc -l)
        [ "$n" -ge 7 ] || die "拆包失败"
        warn "拆包脚本退出码异常，但 $n 个包已生成，继续"
    fi
    stamp pack
}

# ------------------------------------------------------------------ 7. 验证
phase_verify() {
    msg "阶段 7/7：验证"
    local v="$WORK/verify"
    rm -rf "$v"; mkdir -p "$v"
    local f
    for f in "$DIST"/*.deb; do dpkg-deb -x "$f" "$v"; done

    local nplug nmod
    nplug=$(find "$v/usr/lib/x86_64-linux-gnu/vlc/plugins" -name "*.so" 2>/dev/null | wc -l)
    msg "插件数: $nplug"
    [ "$nplug" -lt 100 ] && die "插件数量异常，检查打包规则"

    # 结构自检：插件必须在 libvlccore 同级目录下的 vlc/plugins
    # （VLC 运行时按 libvlccore 的实际位置推导插件路径，位置不对就完全不加载）
    [ -e "$v/usr/lib/x86_64-linux-gnu/libvlccore.so.9" ] || die "缺少 libvlccore.so.9"
    [ -x "$v/usr/bin/vlc" ] || die "缺少 /usr/bin/vlc"
    [ -x "$v/usr/bin/vlc-cache-gen" ] || die "缺少 vlc-cache-gen"
    [ -d "$v/usr/lib/x86_64-linux-gnu/vlc/lua" ] || die "缺少 lua 脚本目录（插件路径推导会出错）"
    msg "目录结构自检通过"

    # 实际能否启动交给 install.sh 用真实用户验证（vlc 在 root 下有启动限制，
    # 在这里跑容易因身份问题误报）
    rm -rf "$v"
    stamp verify
}

# ------------------------------------------------------------------ main
main() {
    msg "构建 VLC $VLC_VERSION → 包版本 $PKG_VERSION"
    done_ env       || phase_env
    done_ source    || phase_source
    done_ deps      || phase_deps
    done_ configure || phase_configure
    done_ make      || phase_make
    done_ install   || phase_install
    done_ pack      || phase_pack
    done_ verify    || phase_verify

    echo
    msg "全部完成。产物："
    ls -lh "$DIST"/*.deb | awk '{printf "   %-8s %s\n", $5, $9}'
    echo
    msg "安装：sudo apt install $DIST/*.deb    （不要用 dpkg -i）"
}

main "$@"
