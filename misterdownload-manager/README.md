# Mister Download Manager（银河麒麟 V10 SP1 重打包）

把 [Mister Download Manager](https://github.com/anefzaoui/misterdownloadmanager) 的官方 Linux x86_64 deb
重打包为 **银河麒麟 V10 SP1（x64、glibc 2.31）** 可安装的 deb。

本目录是 [`xiaofami/kylin-v10sp1-x64-build`](https://github.com/xiaofami/kylin-v10sp1-x64-build) 仓库中的
`misterdownload-manager/` 打包项目。

## 为什么需要重打包

官方 deb 的二进制（Rust 构建）直接链接了 `GLIBC_2.32 / 2.33 / 2.34 / 2.35` 的符号，而银河麒麟
V10 SP1 的系统 glibc 只有 **2.31**。**只改 `Depends` 解决不了问题**：删掉 `Depends` 里的
`libc6 (>= 2.35)` 虽然能让 `dpkg`/`apt` 装上，运行时 ld.so 仍会报：

```
version `GLIBC_2.34' not found (required by ./misterdownloadmanager)
```

本仓库重打包做四件事（不改程序业务逻辑）：

1. `patchelf --add-needed libpthread.so.0 libdl.so.2 libmdmcompat.so`：
   glibc 2.34 起 `pthread_*` / `dl*` 并入 libc，2.31 里它们仍在 `libpthread.so.0` / `libdl.so.2`；
   `libmdmcompat.so` 是本仓库提供的兼容库。
2. 改写 ELF 符号版本（`gen_verneed.py`）：
   - `GLIBC_2.34` 的 `pthread_*` → `libpthread.so.0` 的旧版本（`GLIBC_2.2.5` / `GLIBC_2.12` / `GLIBC_2.3.3` 等）；
   - `GLIBC_2.34` 的 `dlopen/dlsym/dlclose/dlerror` → `libdl.so.2` 的 `GLIBC_2.2.5`；
   - `__libc_start_main@GLIBC_2.34` → `GLIBC_2.2.5`；
   - `hypot/hypotf@GLIBC_2.35` → `GLIBC_2.2.5`；
   - `GLIBC_2.32/2.33` 的 `stat/stat64/lstat64/fstat/fstat64/fstatat64` 等符号改名为 `__mdm_*`，
     由 `libmdmcompat.so` 用本机 `__xstat/__lxstat/__fxstat/__fxstatat` 实现；
   - 重新生成 `.gnu.version_r` 版本表（ld.so 用 SysV ELF hash 校验版本名）。
3. 编译 `libmdmcompat.so`（`mdmcompat.c`）并放进 `/usr/lib/misterdownloadmanager/`，
   给四个可执行文件加 `RUNPATH=$ORIGIN/../lib/misterdownloadmanager`。
4. 重写 `DEBIAN/control`：`libc6 (>= 2.31)`，补上 `libstdc++6`、`libgcc-s1`，版本号加 `+kylin1`。

## 下载与安装

前往本仓库 [Releases](https://github.com/xiaofami/kylin-v10sp1-x64-build/releases)（tag 形如
`mdm-v0.6.1`）下载：

- `MisterDownloadManager-0.6.1+kylin1-linux-x86_64-kylin.deb`
- `misterdownloadmanager-0.6.1-source-for-kylin1.tar.gz`（GPL 合规：上游官方 deb + 重打包脚本）
- `SHA256SUMS`

```bash
sha256sum -c SHA256SUMS
sudo apt install -y ./MisterDownloadManager-0.6.1+kylin1-linux-x86_64-kylin.deb
```

安装后的命令：

```bash
misterdownloadmanager             # 图形界面
misterdownloadmanager --version   # mdm-cli 0.6.1
misterdownloadmanager-cli --help  # 命令行
```

## 自动构建与手动触发

- 每天 UTC 20:40（北京时间次日 04:40）检查上游 `v*` release tag；
- 若发现符合 `^v[0-9]+(\.[0-9]+){1,3}$` 的新版本且该版本 Release 尚不存在，则自动构建并发布；
- 首次为 **v0.6.1**（首次需手动触发）。

手动触发：

```bash
gh workflow run build-misterdownloadmanager.yml -R xiaofami/kylin-v10sp1-x64-build -f ref=v0.6.1
```

重建已存在版本：

```bash
gh workflow run build-misterdownloadmanager.yml -R xiaofami/kylin-v10sp1-x64-build -f force=true
```

## 本机构建（银河麒麟 V10 SP1）

在 glibc 2.31 的银河麒麟 V10 SP1 本机（普通用户）运行：

```bash
# 依赖：dpkg-dev binutils patchelf python3 python3-pyelftools gcc libc6-dev
misterdownload-manager/misterdownloadmanager-kylin-build.sh \
  --deb /path/to/MisterDownloadManager-0.6.1-linux-x86_64.deb \
  --work-dir /tmp/mdm-work --out-dir /tmp/mdm-work/dist
```

脚本会解包官方 deb、重打包并自动调用 `verify-deb.sh` 校验。

## 校验 deb

```bash
misterdownload-manager/verify-deb.sh /path/to/MisterDownloadManager-0.6.1+kylin1-linux-x86_64-kylin.deb
```

可选参数：`--max-glibc 2.31`（默认 2.31）、`--suffix +kylin1`（默认 `+kylin1`）。
成功退出码 0 并输出 `PASS`，失败打印 `FAIL: <原因>` 到 stderr 并非 0 退出。

> ⚠️ `ldd` 结论只在目标 glibc 环境有效：请在麒麟 V10 SP1 本机或 `ubuntu:20.04` 容器
> （glibc 2.31）中运行，不要在较新 glibc 的宿主系统上直接当作兼容性结论。

## 文件清单

```
misterdownload-manager/
├── misterdownloadmanager-kylin-build.sh   本机/容器内重打包脚本
├── container-build.sh                      CI 容器内下载/重打包/校验/源码包/校验和封装
├── verify-deb.sh                           deb 校验脚本
├── gen_verneed.py                          符号版本降级 + .gnu.version_r 重建
├── fixelf_targets.py                       符号 → 目标版本/库 的映射表
├── mdmcompat.c                             stat 族兼容层（编译为 libmdmcompat.so）
└── README.md                               本文档
```

## 限制

- 仅支持 **amd64**；
- 只做 ELF 层兼容补丁，不修改程序逻辑；
- 上游若发布原生支持 glibc 2.31 的包，可直接用新包覆盖；
- 若上游新版本新增了需要更高 GLIBC 版本的符号，`verify-deb.sh` 会失败，需要人工在
  `fixelf_targets.py` 中补充映射；
- 无 apt 软件源、无自动升级。

## 许可证

- 上游：**GPL-3.0-or-later**，<https://github.com/anefzaoui/misterdownloadmanager>；
- 本仓库重打包脚本与产物：GPL-3.0-or-later，见仓库根目录 [LICENSE](../LICENSE)。
