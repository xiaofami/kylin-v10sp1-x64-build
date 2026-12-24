#!/bin/bash
# =============================================================================
# install.sh —— 一键安装本目录 dist/ 下的 VLC deb 包
#
# 为什么要这个脚本：
#   本包由 7 个与发行版同名的子包组成（vlc / vlc-bin / vlc-data /
#   vlc-plugin-base / libvlc5 / libvlccore9 / libvlc-bin）。
#   如果系统里装的是早期"合并成一个大包"的版本，直接升级会有文件冲突，
#   需要先把它卸掉（只卸这一个包，不会动别的）。脚本自动判断并处理。
#
# 用法： sudo ./install.sh
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")" || exit 1

msg()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[注意]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[失败]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "需要 root 权限：sudo ./install.sh"

DIST="$(pwd)/dist"
ls "$DIST"/*.deb >/dev/null 2>&1 || die "找不到 $DIST/*.deb（先跑 build-vlc-deb.sh，或把本脚本放在 dist 同级目录）"

# ---- 1. 检查是否是"旧合并包"：vlc 装了但拆分子包不存在
if dpkg -s vlc >/dev/null 2>&1 && ! dpkg -s vlc-bin >/dev/null 2>&1; then
    warn "检测到旧的合并版 vlc 包，先卸载它（只删本包，不影响系统其它组件）"
    apt-get remove -y vlc || die "卸载旧包失败"
fi

# ---- 2. 安装（apt 会正确处理顺序与依赖）
msg "安装 $(ls "$DIST"/*.deb | wc -l) 个包"
apt-get install -y "$DIST"/*.deb || die "安装失败。若提示依赖问题，试试：sudo apt-get -f install"

# ---- 3. 验证
# 注意：本脚本用 sudo 跑，而 vlc 拒绝以 root 启动，
# 所以要切回真实用户（$SUDO_USER）来验证
msg "验证"
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    su - "$SUDO_USER" -c 'vlc --version 2>/dev/null | head -1' || warn "vlc 启动失败"
    echo
    n=$(su - "$SUDO_USER" -c 'vlc -I dummy --list 2>/dev/null | wc -l')
    if [ "${n:-0}" -gt 100 ]; then
        msg "模块加载正常（$n 条）"
    else
        warn "模块只加载了 ${n:-0} 条，可能有问题，用普通用户跑 vlc -vvv 看日志"
    fi
else
    # 没有 SUDO_USER（直接 root 登录），只能做静态检查
    pn=$(find /usr/lib/x86_64-linux-gnu/vlc/plugins -name "*.so" 2>/dev/null | wc -l)
    if [ "$pn" -gt 100 ]; then
        msg "插件文件 $pn 个（root 下无法启动 vlc 验证，请用普通用户运行 vlc 确认）"
    else
        warn "插件文件只有 $pn 个，可能安装不完整"
    fi
fi

# ---- 4. 提示：之前手动卸过 vlc-bin/vlc-data 的，麒麟互联组件可能被连带卸载
if dpkg -l kylin-connectivity 2>/dev/null | grep -qE "^rc|^un"; then
    echo
    warn "检测到 kylin-connectivity（麒麟互联）处于未安装状态。"
    warn "如果之前手动 apt remove 过 vlc-bin，它可能被连带卸载了，可以这样恢复："
    echo "      sudo apt install kylin-connectivity"
fi

echo
msg "完成。直接输入 vlc 启动图形界面，或 vlc 文件名 播放。"
