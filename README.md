# uu-remote-kylin-build

银河麒麟 V10 SP1（x64、glibc 2.31）系统打包仓库，目前包含两个彼此独立的构建目标：

| 目标 | 产物 | 工作流 | Release tag 示例 |
| --- | --- | --- | --- |
| **UU Remote Linux 被控端**（非官方） | `uu-remote-linux_<版本>+kylin1_amd64.deb` | `build.yml` | `v0.2.85` |
| **VLC**（官方源码构建） | 7 个同名拆分 deb（`vlc` / `vlc-bin` / `vlc-data` / `vlc-plugin-base` / `libvlc5` / `libvlccore9` / `libvlc-bin`） | `build-vlc.yml` | `vlc-v3.0.21-0kylin3` |

两个工作流都使用 `ubuntu:20.04`（glibc 2.31）容器构建，产物均发布在本仓库的 [Releases](https://github.com/xiaofami/uu-remote-kylin-build/releases) 页面。

---

# 一、UU Remote Linux 被控端（非官方）

**非官方**的 UU 远程 Linux 被控端构建：自动跟随上游
[VallierDev/uu-remote-linux](https://github.com/VallierDev/uu-remote-linux) 的 release tag，
在 GitHub Actions 的 `ubuntu:20.04`（glibc 2.31）容器中编译并打包适用于
**银河麒麟 V10 SP1（glibc 2.31 / GLib 2.64 / X11）** 的 deb 包。

> ⚠️ **本项目为个人非官方构建，与网易（NetEase）及相关公司无关。**
> 上游项目本身同样声明与 NetEase 无关；本仓库只负责构建与打包，不修改业务逻辑。

## 下载

前往本仓库的 [Releases](https://github.com/xiaofami/uu-remote-kylin-build/releases) 页面下载。
每个版本包含：

- `uu-remote-linux_<版本>+kylin1_amd64.deb` — 可安装的 deb
- `uu-remote-linux-<版本>-source-for-kylin1.tar.gz` — 对应源码包（GPL 合规）
- `SHA256SUMS` — 校验和

校验与安装（以 `v0.2.85` 为例）：

```bash
sha256sum -c SHA256SUMS
sudo apt install -y ./uu-remote-linux_0.2.85+kylin1_amd64.deb
systemctl --user daemon-reload
systemctl --user enable --now uuremote-native.service
uuremote-server show
```

## 自动构建与手动触发

- 每天 UTC 20:17（北京时间次日 04:17）检查上游 `v*` release tag；
- 若发现符合 `^v[0-9]+(\.[0-9]+){1,3}$` 的新版本且该版本 Release 尚不存在，则自动构建并发布；
- 若该版本 Release 已存在，本次运行会跳过（日志输出 `SKIP:`）；
- 首次版本为 **v0.2.85**（首次需手动触发）。

手动触发方式：

1. 网页：Actions → **Build Kylin deb** → **Run workflow**，可填 `ref`（上游 tag）并选择是否 `force` 强制重建；
2. 或使用 `gh` CLI：

```bash
gh workflow run build.yml -R xiaofami/uu-remote-kylin-build -f ref=v0.2.85
```

若该版本 Release 已存在并需要强制重建/更新资产，加 `-f force=true`（`ref` 留空则自动解析上游最新 tag）：

```bash
gh workflow run build.yml -R xiaofami/uu-remote-kylin-build -f force=true
```

## 本地自行构建（麒麟本机）

在银河麒麟 V10 SP1 等 glibc 2.31 环境、使用**普通桌面用户**（不要用 root）运行：

```bash
scripts/uu-remote-kylin-build.sh --ref v0.2.85 --work-dir <工作目录> --out-dir <输出目录>
```

脚本会检查编译依赖（缺依赖时按提示安装，或加 `--install-deps` 自动 sudo 安装）、
在需要时安装 Rust（>= 1.85）、自动处理 GLib < 2.68 的 `g_memdup2` 兼容问题、默认仅编译 X11；
可选 `--install` 在打包后安装并启用用户级 systemd 服务。详见 `scripts/uu-remote-kylin-build.sh --help`。

## 校验 deb

```bash
scripts/verify-deb.sh /path/to/uu-remote-linux_0.2.85+kylin1_amd64.deb
```

可选参数：`--max-glibc 2.31`（默认 2.31）、`--suffix +kylin1`（默认 `+kylin1`）。
成功退出码 0 并输出 `PASS`，失败打印 `FAIL: <原因>` 到 stderr 并非 0 退出。

> ⚠️ 校验中的 `ldd` 结论只在目标 glibc 环境有效：请在麒麟 V10 SP1 本机或
> `ubuntu:20.04` 容器（glibc 2.31）中运行，不要在较新 glibc 的宿主系统上直接当作兼容性结论。

## 构建流程简述

GitHub Actions 工作流 `.github/workflows/build.yml`：

1. 校验/解析上游 tag（`git ls-remote`，不依赖额外 API 额度）；
2. 检查该版本 Release 是否已存在，按规则跳过或继续；
3. 拉取 `ubuntu:20.04` 镜像，在容器内 `.github/scripts/container-build.sh` 里安装依赖、创建普通用户 `builder`、调用 `scripts/uu-remote-kylin-build.sh` 编译打包、调用 `scripts/verify-deb.sh` 校验；
4. 生成对应源码包（含上游源码、`kylin-changes.patch`、`SOURCE_COMMIT`、`UPSTREAM_TAG` 与构建脚本）和 `SHA256SUMS`；
5. 上传 Actions artifact，并创建/更新 GitHub Release。

## 限制

- 仅支持 **amd64**，不支持 arm64 或非 glibc 2.31 目标；
- 仅编译 **X11** 后端，不包含 Wayland / portal / viewer 特性；
- 依赖与银河麒麟 V10 SP1 相近的库版本（glibc 2.31、GLib 2.64）；其它发行版未测试；
- 无 apt 软件源、无自动升级；
- 公开仓库如果超过 60 天无提交活动，GitHub 可能暂停定时工作流，可在 Actions 页手动 Enable 或手动触发；
- 请勿分享账号登录凭据、二维码登录信息或任何登录态数据；本仓库与工作流不读取、不打包任何用户配置；
- 上游新版本若引入新的系统依赖或 GLib 2.68+ API，构建会失败并停止发布，需要人工调整脚本或依赖列表。

---

# 二、VLC（银河麒麟 V10 SP1，x64）

从 VLC 官方源码构建的 7 个同名 deb 包（`vlc` / `vlc-bin` / `vlc-data` / `vlc-plugin-base` / `libvlc5` / `libvlccore9` / `libvlc-bin`）。
拆成同名包的目的是让 apt 走正常升级路径：不触发 `Conflicts` 卸载，避免连带卸掉依赖 `vlc-bin` / `vlc-plugin-base` 的 `kylin-connectivity` 等系统组件。

> ⚠️ **非 VideoLAN 官方二进制包**；VLC 采用 GPL-2.0-or-later，本仓库脚本采用 GPL-3.0-or-later。

## VLC：下载与安装

前往 [Releases](https://github.com/xiaofami/uu-remote-kylin-build/releases) 查找 tag `vlc-v3.0.21-0kylin3`（或更新版本），每个 Release 包含：

- 7 个 deb：`vlc_3.0.21-0kylin3_amd64.deb`、`vlc-bin_...`、`vlc-data_...`、`vlc-plugin-base_...`、`libvlc5_...`、`libvlccore9_...`、`libvlc-bin_...`
- `vlc-3.0.21-source.tar.xz` — 对应 VLC 官方源码包（GPL 合规）
- `SHA256SUMS` — 全部资产的校验和

```bash
sha256sum -c SHA256SUMS
# 7 个 deb 放同一目录后（apt 会自动处理升级顺序）：
sudo apt install -y ./vlc_3.0.21-0kylin3_amd64.deb \
  ./libvlc5_3.0.21-0kylin3_amd64.deb ./libvlccore9_3.0.21-0kylin3_amd64.deb \
  ./libvlc-bin_3.0.21-0kylin3_amd64.deb ./vlc-bin_3.0.21-0kylin3_amd64.deb \
  ./vlc-data_3.0.21-0kylin3_amd64.deb ./vlc-plugin-base_3.0.21-0kylin3_amd64.deb
# 或把 7 个 deb 放到 vlc/dist/ 后执行 sudo ./vlc/install.sh
```

## VLC：触发在线构建

`build-vlc.yml` 为手动触发，输入 `version`（VLC 源码版本）、`revision`（打包修订，默认 `0kylin3`）与 `force`（是否覆盖已有 Release）：

```bash
gh workflow run build-vlc.yml -R xiaofami/uu-remote-kylin-build -f version=3.0.21

# 重建已有版本
gh workflow run build-vlc.yml -R xiaofami/uu-remote-kylin-build \
  -f version=3.0.21 -f revision=0kylin3 -f force=true
```

## VLC：本机构建与校验

在银河麒麟 V10 SP1 本机普通用户下运行（有 root 时用 apt 装依赖；无 root 时自动把 `-dev` 包解到本地 sysroot）：

```bash
# 编译 + 拆成 7 个 deb（默认源码 3.0.21，包版本 3.0.21-0kylin3）
vlc/build-vlc-deb.sh

# 校验 7 个产物（元数据、插件路径与数量、ldd、GLIBC 上限 2.31）
vlc/verify-vlc-debs.sh vlc/dist --version 3.0.21 --revision 0kylin3

# 安装（自动处理早期合并包）
sudo vlc/install.sh
```

详细构建说明、排错与已知限制见 [vlc/README.md](vlc/README.md)。

## 许可证

- UU Remote 构建脚本与产物：**GPL-3.0-or-later**，见 [LICENSE](LICENSE)；上游源码：<https://github.com/VallierDev/uu-remote-linux>。
- VLC：**GPL-2.0-or-later**；每个 VLC Release 附带对应源码包 `vlc-<版本>-source.tar.xz`，构建脚本见 `vlc/` 与 `.github/`。
