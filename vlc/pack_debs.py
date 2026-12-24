#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
把 vlc 的 make install 产物（DESTDIR）拆成与发行版同名的多个 deb 包。

为什么要拆：发行版把 vlc 拆成 vlc / vlc-bin / vlc-data / vlc-plugin-base /
libvlc5 / libvlccore9 / libvlc-bin 七个包，并且有别的软件（如 kylin-connectivity）
依赖其中的 vlc-bin / vlc-plugin-base。如果只出一个合并包，apt 就只能通过
"Conflicts 卸载" 的方式来安装，会连带把依赖它的软件一起卸掉，必须手动 remove。
拆成同名包后，apt 走的是正常升级路径：不卸载任何东西，依赖天然满足。

用法：
  python3 pack_debs.py --stage <DESTDIR> --version 3.0.21-0kylin3 --outdir ./dist
"""

import argparse, glob, os, re, shutil, signal, subprocess, sys, tempfile

# 输出被 head/tail 截断时，Python 3.13 会抛 BrokenPipeError 并以非 0 退出，
# 让调用方误判成"打包失败"。恢复经典的 SIGPIPE 行为。
try:
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
except (AttributeError, ValueError):
    pass

# ---------------------------------------------------------------- 包划分
# files: 相对 DESTDIR 的路径模式（glob）。一个文件只应落进一个包。
# deps_internal: 对同批其它子包的依赖（会补上 = 版本）
# extra_deps: 额外恒定的依赖
PKGS = {
    "libvlccore9": {
        "files": ["usr/lib/*/libvlccore.so.9*"],
        "deps_internal": [],
        "section": "libs",
        "desc": "base library for VLC and its modules",
    },
    "libvlc5": {
        "files": ["usr/lib/*/libvlc.so.5*"],
        "deps_internal": ["libvlccore9"],
        "section": "libs",
        "desc": "multimedia player and streamer library",
    },
    "libvlc-bin": {
        "files": ["usr/bin/vlc-cache-gen"],
        "deps_internal": ["libvlc5"],
        "section": "video",
        "desc": "tools for VLC's base library",
    },
    "vlc-data": {
        "files": ["usr/share/*"],
        "deps_internal": [],
        "section": "video",
        "desc": "common data for VLC",
    },
    "vlc-bin": {
        "files": [
            "usr/bin/vlc",
            "usr/bin/cvlc",
            "usr/bin/rvlc",
            "usr/bin/qvlc",
            "usr/bin/nvlc",
            "usr/lib/*/vlc/lua/*",
            "usr/lib/*/vlc/libvlc_xcb_events.so*",
        ],
        "deps_internal": ["libvlc5", "libvlc-bin"],
        "section": "video",
        "desc": "binaries from VLC",
    },
    "vlc-plugin-base": {
        "files": ["usr/lib/*/vlc/plugins/*"],
        "deps_internal": ["vlc-data", "libvlccore9"],
        "section": "video",
        "desc": "multimedia player and streamer (base plugins)",
    },
    # 元包：内容为空，只负责把上面几块拉进来，保持与发行版同名同习惯
    "vlc": {
        "files": [],
        "deps_internal": ["vlc-bin", "vlc-plugin-base"],
        "section": "video",
        "desc": "multimedia player and streamer (built from source)",
    },
}


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, errors="ignore", **kw)


def build_dpkg_index():
    """扫描 /var/lib/dpkg/info/*.list 建立 {文件路径: 包名} 索引。

    比 `dpkg -S` 逐个查快几个数量级（后者每次都要重读数据库），
    也比一次批量传所有路径可靠（输出里会混进报错行）。
    """
    idx = {}
    for f in glob.glob("/var/lib/dpkg/info/*.list"):
        pkg = os.path.basename(f)[:-5].split(":")[0]
        try:
            with open(f, errors="ignore") as fh:
                for line in fh:
                    idx[line.strip()] = pkg
        except OSError:
            pass
    return idx


def elf_files(root):
    out = []
    for dirpath, _, names in os.walk(root):
        for n in names:
            p = os.path.join(dirpath, n)
            try:
                if os.path.islink(p):
                    continue
                with open(p, "rb") as fh:
                    if fh.read(4) == b"\x7fELF":
                        out.append(p)
            except OSError:
                pass
    return out


def system_deps(stage_root, libdir, idx, self_pkgs):
    """对包内所有 ELF 跑 ldd，反推它依赖的系统包（排除本批自己出的包）。"""
    env = dict(os.environ, LD_LIBRARY_PATH=libdir)
    paths = set()
    for exe in elf_files(stage_root):
        r = sh(["ldd", exe], env=env)
        for line in r.stdout.splitlines():
            m = re.search(r"=>\s+(\S+)", line.strip())
            if m and not m.group(1).startswith(stage_root):
                paths.add(m.group(1))
    pkgs = set()
    for path in paths:
        # usrmerge：/lib 是 /usr/lib 的软链，两种写法都要试，否则会漏 libc6/libgcc-s1
        cands = [path]
        if path.startswith("/lib/"):
            cands.append(path.replace("/lib/", "/usr/lib/", 1))
        elif path.startswith("/usr/lib/"):
            cands.append(path.replace("/usr/lib/", "/lib/", 1))
        for c in cands:
            if c in idx:
                p = idx[c]
                if p not in self_pkgs:
                    pkgs.add(p)
                break
    return pkgs


def collect_files(stage, patterns):
    """把 stage 下匹配 patterns 的路径收集起来（相对路径）。

    注意：glob 的 `*` 不跨目录，而这里经常要"整个目录"。所以匹配到目录时
    递归展开它的全部内容，否则只会收到目录本身，包就空了。
    """
    hits = set()
    for pat in patterns:
        for p in glob.glob(os.path.join(stage, pat), recursive=True):
            if os.path.isdir(p) and not os.path.islink(p):
                for dirpath, _, names in os.walk(p):
                    for n in names:
                        hits.add(os.path.relpath(os.path.join(dirpath, n), stage))
            else:
                hits.add(os.path.relpath(p, stage))
    return sorted(hits)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stage", required=True, help="make install 的 DESTDIR")
    ap.add_argument("--version", required=True, help="包版本，如 3.0.21-0kylin3")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--maintainer", default="xiaoxiao <xiaoxiao@localhost>")
    ap.add_argument("--keep", action="store_true", help="保留临时暂存目录")
    args = ap.parse_args()

    stage = os.path.abspath(args.stage)
    outdir = os.path.abspath(args.outdir)
    ver = args.version
    vlc_upstream = ver.split("-", 1)[0]
    plugin_dir = os.path.join(stage, "usr/lib/x86_64-linux-gnu/vlc/plugins")
    plugin_count = 0
    for _dirpath, _dirs, _names in os.walk(plugin_dir):
        plugin_count += sum(1 for _n in _names if _n.endswith(".so"))
    os.makedirs(outdir, exist_ok=True)
    # 暂存目录放在 outdir 的**上一级**：既不在产物目录里堆文件，
    # 又保证跟产物同分区（/tmp 常是 10M tmpfs，放那会写炸）
    parent = os.path.dirname(outdir.rstrip("/")) or "."
    work = tempfile.mkdtemp(prefix=".vlc-pack-stage-", dir=parent)
    os.makedirs(work, exist_ok=True)

    self_pkgs = set(PKGS)
    idx = build_dpkg_index()
    print("已建立 dpkg 文件索引: %d 条" % len(idx))

    built = []
    covered = set()

    for name, spec in PKGS.items():
        root = os.path.join(work, name)
        os.makedirs(os.path.join(root, "DEBIAN"))
        files = collect_files(stage, spec["files"])
        if not files and name != "vlc":
            print("  !! %s 没有匹配到任何文件，请检查划分规则" % name, file=sys.stderr)
        for rel in files:
            src = os.path.join(stage, rel)
            dst = os.path.join(root, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.islink(src):
                if not os.path.lexists(dst):
                    os.symlink(os.readlink(src), dst)
            elif os.path.isdir(src):
                os.makedirs(dst, exist_ok=True)
            else:
                shutil.copy2(src, dst)
            covered.add(rel)

        # 依赖：本批内部包（带 = 版本）+ 系统库
        deps = ["%s (= %s)" % (d, ver) for d in spec["deps_internal"]]
        sysdeps = system_deps(root, os.path.join(stage, "usr/lib/x86_64-linux-gnu"), idx, self_pkgs)
        deps.extend(sorted(sysdeps))
        deps = [d for d in deps if d]

        installed_kb = 0
        for dirpath, _, names in os.walk(root):
            for n in names:
                p = os.path.join(dirpath, n)
                if not os.path.islink(p):
                    installed_kb += os.path.getsize(p)
        installed_kb = installed_kb // 1024 + 1

        ctrl = ["Package: %s" % name,
                "Version: %s" % ver,
                "Section: %s" % spec["section"],
                "Priority: optional",
                "Architecture: amd64",
                "Installed-Size: %d" % installed_kb,
                "Maintainer: %s" % args.maintainer]
        if deps:
            ctrl.append("Depends: " + ", ".join(deps))
        if name == "vlc-bin":
            # 老 vlc-bin 的 /usr/bin/vlc 由本包接管
            ctrl.append("Provides: vlc")
        if name == "vlc-data":
            ctrl.append("Provides: vlc-data")
        ctrl.append("Homepage: https://www.videolan.org/vlc/")
        ctrl.append("Description: %s" % spec["desc"])
        if name == "vlc":
            ctrl.append(" VLC %s, 由上游源码为本机 (银河麒麟 V10 SP1, glibc 2.31)" % vlc_upstream)
            ctrl.append(" 编译。含 ffmpeg 解码、Qt5 图形界面、XCB/EGL/GL 视频输出、")
            ctrl.append(" ALSA 音频、DVD/蓝光/网络串流，共 %d 个插件模块。" % plugin_count)
            ctrl.append(" 本包为元包，实际文件在 vlc-bin / vlc-data / vlc-plugin-base 中。")
        else:
            ctrl.append(" 由 VLC %s 源码为银河麒麟 V10 SP1 编译。" % vlc_upstream)
        with open(os.path.join(root, "DEBIAN", "control"), "w") as fh:
            fh.write("\n".join(ctrl) + "\n")

        # 只有真正装库/可执行文件的包才需要刷新缓存
        postinst = ["#!/bin/sh", "set -e", 'if [ "$1" = "configure" ]; then', "  ldconfig"]
        if name == "vlc-data":
            postinst += [
                "  CACHE=/usr/lib/x86_64-linux-gnu/vlc/plugins/plugins.dat",
                "  if [ -x /usr/bin/vlc-cache-gen ] && [ -d /usr/lib/x86_64-linux-gnu/vlc/plugins ]; then",
                '    rm -f "$CACHE"',
                "    /usr/bin/vlc-cache-gen /usr/lib/x86_64-linux-gnu/vlc/plugins >/dev/null 2>&1 || rm -f \"$CACHE\"",
                "  fi",
            ]
        postinst += ["fi", "exit 0"]
        p = os.path.join(root, "DEBIAN", "postinst")
        with open(p, "w") as fh:
            fh.write("\n".join(postinst) + "\n")
        os.chmod(p, 0o755)

        # 权限规范化：目录 755、普通文件 644、可执行 755
        # 注意跳过 DEBIAN/ —— 里面的 postinst 必须保持 755，dpkg-deb 会校验
        for dirpath, dirnames, names in os.walk(root):
            if os.sep + "DEBIAN" in dirpath:
                continue
            os.chmod(dirpath, 0o755)
            for n in names:
                fp = os.path.join(dirpath, n)
                if os.path.islink(fp):
                    continue
                mode = 0o755 if os.access(fp, os.X_OK) and "/usr/bin/" in fp else 0o644
                os.chmod(fp, mode)

        deb = os.path.join(outdir, "%s_%s_amd64.deb" % (name, ver))
        env = dict(os.environ, TMPDIR=os.path.join(work, "tmp"))
        os.makedirs(env["TMPDIR"], exist_ok=True)
        r = subprocess.run(["dpkg-deb", "--build", root, deb], env=env,
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(r.stderr, file=sys.stderr)
            sys.exit("打包失败: %s" % name)
        built.append(deb)
        print("  %-16s %6d KB  %d 个文件" % (name, installed_kb, len(files)))

    # 检查有没有文件漏分（会变成"谁都不管"的孤儿）
    all_stage = set()
    for dirpath, _, names in os.walk(stage):
        for n in names:
            all_stage.add(os.path.relpath(os.path.join(dirpath, n), stage))
    orphan = sorted(all_stage - covered)
    if orphan:
        print("\n警告：以下文件没有被任何包收录（打包规则可能漏了）:", file=sys.stderr)
        for o in orphan[:20]:
            print("   " + o, file=sys.stderr)

    if not args.keep:
        shutil.rmtree(work, ignore_errors=True)

    print("\n生成 %d 个包 -> %s" % (len(built), outdir))
    for b in built:
        print("  " + os.path.basename(b))


if __name__ == "__main__":
    main()
