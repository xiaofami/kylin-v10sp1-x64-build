# VLC for 银河麒麟 V10 SP1 —— 源码构建与打包

从 VLC 官方源码构建适用于银河麒麟桌面 V10 SP1（x64、glibc 2.31、Qt 5.12、ffmpeg 4.2）的 7 个同名 deb 包。
本目录是 [`xiaofami/kylin-v10sp1-x64-build`](https://github.com/xiaofami/kylin-v10sp1-x64-build) 仓库中的 `vlc/` 打包项目。

---

## 一、直接用

### 从 GitHub Releases 下载（推荐）

前往本仓库的 [Releases](https://github.com/xiaofami/kylin-v10sp1-x64-build/releases)（tag 形如 `vlc-v3.0.21-0kylin3`）下载 7 个 deb、源码包和 `SHA256SUMS`，然后：

```bash
sha256sum -c SHA256SUMS
# 把 7 个 deb 放到同一个目录（如 ./dist/），再执行：
sudo apt install -y ./vlc_3.0.21-0kylin3_amd64.deb \
  ./libvlc5_3.0.21-0kylin3_amd64.deb ./libvlccore9_3.0.21-0kylin3_amd64.deb \
  ./libvlc-bin_3.0.21-0kylin3_amd64.deb ./vlc-bin_3.0.21-0kylin3_amd64.deb \
  ./vlc-data_3.0.21-0kylin3_amd64.deb ./vlc-plugin-base_3.0.21-0kylin3_amd64.deb
# 或把 7 个 deb 放到本目录的 dist/ 后：
sudo ./install.sh
```

### 触发 GitHub Actions 在线构建

```bash
gh workflow run build-vlc.yml -R xiaofami/kylin-v10sp1-x64-build -f version=3.0.21

# 重建已存在版本 / 指定打包修订
gh workflow run build-vlc.yml -R xiaofami/kylin-v10sp1-x64-build \
  -f version=3.0.21 -f revision=0kylin3 -f force=true
```

工作流会在 `ubuntu:20.04`（glibc 2.31）容器中编译、校验并发布 Release（tag `vlc-v<version>-<revision>`）。

### 本机构建（银河麒麟 V10 SP1）

```bash
# 构建（约 15~40 分钟，取决于机器）
./build-vlc-deb.sh

# 校验产物
./verify-vlc-debs.sh dist --version 3.0.21 --revision 0kylin3

# 安装
sudo ./install.sh
```

构建新版本：

```bash
VLC_VERSION=3.0.23 PKG_REVISION=0kylin1 ./build-vlc-deb.sh
```

装完直接敲 `vlc` 启动，或 `vlc 某个文件`。

---

## 二、为什么要自己编

麒麟 V10 SP1 的软件源里 VLC 停留在 **3.0.9.2**（2020 年）。想用新版，三条路都堵：

| 来源 | 版本 | 问题 |
|---|---|---|
| 麒麟源 / Ubuntu 20.04 源 | 3.0.9.2 | 就是现在这个，没得升 |
| Debian 11 (bullseye) | 3.0.21 | 要求 Qt ≥ 5.15、libplacebo72、libx264-160；本机 Qt 是 5.12，**升 Qt 会砸掉整个桌面** |
| VLC 官方 | 只有 tar.xz / snap / flatpak | 没有 deb |

所以从官方源码编译，链接本机的 Qt 5.12 + ffmpeg 4.2，ABI 自洽。

---

## 三、产物说明

`dist/` 下是 **7 个包**，包名与发行版一致：

| 包名 | 内容 |
|---|---|
| `vlc` | 元包，只负责依赖，无实际文件 |
| `vlc-bin` | `/usr/bin/vlc` 及 cvlc/rvlc/qvlc/nvlc、lua 脚本、xcb 事件库 |
| `vlc-data` | `/usr/share/vlc`（皮肤、图标、翻译、桌面文件） |
| `vlc-plugin-base` | 340 个插件模块 |
| `libvlc5` | `libvlc.so.5` |
| `libvlccore9` | `libvlccore.so.9` |
| `libvlc-bin` | `vlc-cache-gen`（插件缓存工具） |

### 为什么拆成 7 个而不是一个大包

一开始我打的是单个大包，结果必须手动 `apt remove vlc-data vlc-bin` 才能装上——因为：

- 系统里的 `kylin-connectivity`（麒麟互联/多屏协同）**硬依赖** `vlc-bin` 和 `vlc-plugin-base`
- 合并包只能靠 `Conflicts` 让 apt 卸掉这两个包
- 卸掉之后 `kylin-connectivity` 的依赖就断了，apt 会把**它**也一起卸掉

拆成同名包后，apt 走的是**正常升级**路径：`vlc-bin` 3.0.9.2 → 3.0.21 是升级，不是卸载，
依赖关系天然满足。实测规划结果：

```
升级 4 个：libvlc-bin  libvlc5  libvlccore9  vlc
新装 3 个：vlc-bin  vlc-data  vlc-plugin-base
卸载 0 个
```

**装之前不用卸任何东西。**

---

## 四、构建脚本做了什么

分 7 个阶段，每阶段成功后留 `.stamp` 标记，中断后重跑会跳过已完成的步骤。
想从头再来就删掉工作目录（默认 `~/vlc-build-work`）。

```
0. 环境检查     判断是否有 root；设置 TMPDIR 到大分区
1. 下载源码     清华镜像，tar.xz 解到工作目录（绝不落 /tmp）
2. 装依赖       有 root 用 apt；无 root 则下载所有 -dev 包解到本地 sysroot
3. configure    修正已知的检测误判；确认 Qt/ffmpeg 都被识别
4. make         -k 并行编译，缺库时一次性报全
5. install      安装到暂存目录，重新整理目录布局
6. 拆包         按发行版的方式拆成 7 个包
7. 验证         解包实测模块加载数
```

### 几个必须知道的坑（脚本已处理，但你改脚本时要留意）

**1. `/tmp` 常常只有 10MB**
`dpkg-deb` 用 xz 压缩时写临时文件到 `/tmp`，会直接报「设备上没有空间」。
脚本全程把 `TMPDIR` 指到工作目录。

**2. configure 的 `ssize_t` 误判（最隐蔽）**
某些 glibc/gcc 组合上，configure 检测 `ssize_t` 会失败，于是它 `#define ssize_t int`。
这之后**所有**头文件和函数检测都会连锁失败（asprintf、C++11、fontconfig 全变 undef），
编译时报：

```
error: declaration of 'int vasprintf(char**, const char*, ...) throw ()' has a different exception specifier
```

看起来很吓人，其实根子在上面。脚本直接改掉 configure 里那一行检测。
判断后遗症的方法：`grep "define HAVE_" config.h`，如果大量关键宏是 `/* #undef */` 就是这个毛病。

**3. configure 末尾报 `cannot find input file: Makefile.in`**
它调用 `config.status` 时工作目录跑偏了。此时 `config.status` 本身是对的，
手动 `sh ./config.status` 就能正常生成全部 Makefile。脚本会自动这么干。

**4. moc/uic/rcc 是空壳**
系统 `/usr/bin/moc` 常常只是 `qtchooser` 的壳子，后端 `/usr/lib/qt5/bin/moc` 不存在
（因为 `qtbase5-dev-tools` 没装）。一调就报 `could not exec`。
脚本用 sysroot 里真正的 moc，并把**所有** Makefile（不止顶层）里的路径都改掉——
只改顶层的话，`modules/Makefile` 里还是旧路径，编到插件就挂。

**5. 插件路径必须跟着 libvlccore 走（装错就完全不能用）**
VLC 运行时不看编译时的固定路径，而是从 `/proc/self/maps` 找到 libvlccore 的实际位置，
然后：

```
libdir  = <libvlccore 所在目录>/vlc
插件目录 = libdir/plugins
```

所以库放在 `/usr/lib/x86_64-linux-gnu/` 时，插件**必须**在
`/usr/lib/x86_64-linux-gnu/vlc/plugins`，而不是 `make install` 默认的 `/usr/lib/vlc/plugins`。

放错的表现极具迷惑性：**插件一个都加载不了，`-vvv` 连一行日志都不打**
（因为 logger 本身也是插件），`--list` 只剩 `core` 一个，GUI 打不开、播放没反应。
脚本在 install 阶段统一挪好，并重新生成缓存。

**6. 链接时用了静态库**
`-dev` 包里的 `.so` 是指向运行时库的软链，如果目标不在 sysroot 里就是悬空的，
链接器会跳过它、退回同目录的 `.a`，然后报：

```
relocation R_X86_64_PC32 against symbol ... can not be used when making a shared object; recompile with -fPIC
```

脚本解压后统一修复悬空软链。

---

## 五、常见问题

**Q：构建失败提示 `cannot find -lXXX`**
缺一个 `-dev` 包。看提示里的库名，`apt install libXXX-dev` 后重跑
（脚本会跳过已完成阶段，只重编）。

**Q：编译通过但 vlc 打不开界面 / 播放没反应**
先跑 `vlc -vvv 文件名 2>&1 | head -50` 看日志。
如果一行日志都没有 → 99% 是插件路径问题（见上面第 5 条），检查
`/usr/lib/x86_64-linux-gnu/vlc/plugins/` 是否存在且里面有 340 个 `.so`。

**Q：`apt install` 报要卸载一堆东西**
说明用错包了（拿到的是旧的合并包）。用本目录 `install.sh`，它会先认出来并清理。

**Q：装完发现 `kylin-connectivity` 没了**
之前手动 `apt remove vlc-bin` 时被连带卸载的。恢复：

```bash
sudo apt install kylin-connectivity
```

**Q：想换 faster 的源**
脚本默认用清华镜像。改 `VLC_MIRROR` 环境变量即可，例如：

```bash
VLC_MIRROR=https://mirrors.aliyun.com/videolan/vlc ./build-vlc-deb.sh
```

**Q：只想重打包，不想重编译**
`~/.vlc-build-work/stage` 里有整理好的文件树，直接：

```bash
python3 pack_debs.py --stage ~/vlc-build-work/stage --version 3.0.21-0kylin3 --outdir ./dist
```

---

## 六、已知限制

- **`a52` / `pulse` / `libplacebo` / `skins2` 未启用**：
  a52 解码由 ffmpeg 接管（AC-3 正常）；pulse 因为麒麟源的 `libpulse-dev` 与已装
  `libpulse0` 版本冲突装不上，音频走 ALSA（正常）；libplacebo 系统没有此库；
  skins2 皮肤界面缺依赖。以上都不影响常规播放。
- **`libvlc5` / `libvlccore9` 由本包提供**：
  同名升级后，这两个包里的文件就是 3.0.21 的。若以后 `apt upgrade` 把它们降回
  3.0.9.2，重跑 `install.sh` 即可。不建议 `apt-mark hold`，会让系统状态更绕。
- **只针对 x64**：脚本里的路径、multiarch 目录名都是写死的 `x86_64-linux-gnu`。
  移植到 arm64 需要改 `pack_debs.py` 里的目录名。

---

## 七、文件清单

```
vlc/
├── build-vlc-deb.sh    主构建脚本（7 阶段；支持 WORK/DIST 环境变量）
├── pack_debs.py        把 install 产物拆成 7 个 deb
├── install.sh          一键安装（自动处理旧包冲突）
├── verify-vlc-debs.sh  校验 7 个产物包（元数据/目录结构/ldd/glibc 上限）
├── container-build.sh  CI 容器内构建/校验/源码包/SHA256SUMS 封装
├── README.md           本文档
└── dist/               本机构建产物（构建后生成，已被 .gitignore 忽略）
```

CI 工作流：`.github/workflows/build-vlc.yml`（调用本目录的 `container-build.sh`）。

## 八、许可证

VLC 本身采用 **GPL-2.0-or-later**；本仓库的构建脚本遵循 **GPL-3.0-or-later**。
每个 Release 附带对应版本的 VLC 官方源码包 `vlc-<版本>-source.tar.xz`，构建脚本见本目录与 `.github/workflows/build-vlc.yml`。
