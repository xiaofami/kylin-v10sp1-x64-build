# kylin-v10sp1-x64-build

银河麒麟 V10 SP1（x64、glibc 2.31）系统打包仓库。每个打包项目使用独立文件夹，脚本与说明互不干扰：

| 项目 | 目录 | 产物 | 工作流 | Release tag 示例 |
| --- | --- | --- | --- | --- |
| **UU Remote Linux 被控端**（非官方） | [`uu-remote/`](uu-remote/README.md) | `uu-remote-linux_<版本>+kylin1_amd64.deb` | `.github/workflows/build-uu-remote.yml` | `v0.2.85` |
| **VLC**（官方源码构建） | [`vlc/`](vlc/README.md) | 7 个同名拆分 deb（`vlc` / `vlc-bin` / `vlc-data` / `vlc-plugin-base` / `libvlc5` / `libvlccore9` / `libvlc-bin`） | `.github/workflows/build-vlc.yml` | `vlc-v3.0.21-0kylin3` |

两个工作流都使用 `ubuntu:20.04`（glibc 2.31）容器构建，产物均发布在本仓库的
[Releases](https://github.com/xiaofami/kylin-v10sp1-x64-build/releases) 页面。

## 目录结构

```
.
├── uu-remote/                 # UU Remote Linux 被控端（非官方）打包项目
│   ├── README.md
│   ├── uu-remote-kylin-build.sh
│   ├── verify-deb.sh
│   └── container-build.sh
├── vlc/                       # VLC 官方源码构建与拆包项目
│   ├── README.md
│   ├── build-vlc-deb.sh
│   ├── pack_debs.py
│   ├── install.sh
│   ├── verify-vlc-debs.sh
│   └── container-build.sh
├── .github/workflows/
│   ├── build-uu-remote.yml    # UU Remote 自动/手动构建发布
│   └── build-vlc.yml          # VLC 手动构建发布
├── LICENSE
└── README.md
```

## 各项目说明

- **UU Remote Linux 被控端（非官方）**：下载、安装、本机构建与校验见 [uu-remote/README.md](uu-remote/README.md)
- **VLC 源码构建**：拆包说明、本机构建、排错与已知限制见 [vlc/README.md](vlc/README.md)

## 手动触发构建

```bash
# UU Remote（ref 留空自动取上游最新 tag；已有 Release 时需加 -f force=true 重建）
gh workflow run build-uu-remote.yml -R xiaofami/kylin-v10sp1-x64-build -f ref=v0.2.85

# VLC（默认 3.0.21 / 0kylin3；已有 Release 时需加 -f force=true 重建）
gh workflow run build-vlc.yml -R xiaofami/kylin-v10sp1-x64-build -f version=3.0.21 -f revision=0kylin3
```

## 许可证

- UU Remote 构建脚本与产物：**GPL-3.0-or-later**，见 [LICENSE](LICENSE)；上游源码：<https://github.com/VallierDev/uu-remote-linux>。
- VLC：**GPL-2.0-or-later**；每个 VLC Release 附带对应源码包 `vlc-<版本>-source.tar.xz`，构建脚本见 [vlc/README.md](vlc/README.md)。
