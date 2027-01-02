# r3swrt

NanoPi R3S（RK3566）专用固件：**友善官方 25.12 镜像为底 + 预编译 apk 注入**。
`main` 是主分支，`dev` 为开发分支。内核、U-Boot、rkbin 和设备树保持友善官方发布的字节，
本仓库不编译 FriendlyWrt，也不改硬件底层。

## 设计原则

**硬件底层严格使用友善官方镜像，不改一处**
- 底包：工作流从
  [friendlyarm/Actions-FriendlyWrt](https://github.com/friendlyarm/Actions-FriendlyWrt/releases)
  的 Releases 动态拉取最新的 R3S 官方包
  `images-R3S-Series-FriendlyWrt-*.tgz`，文件名以官方发布资源为准，不在本仓库写死。
  需要固定某一版时，可设置 `OFFICIAL_URL` 覆盖下载地址。
- 内核 / U-Boot / rkbin / DTB 原样保留
- 本仓库只做用户态：卸载不用的官方预装服务、注入预编译 apk、按 25.12.7
  公告升级 uhttpd / dnsmasq / odhcpd、按动态保护名单升级其余用户态包、
  改 LAN 地址、把 WireGuard 菜单挪到「服务」

## 构建流程

GitHub Actions 工作流 **Build r3swrt from official rootfs**
（`.github/workflows/build-official-rootfs.yml`）调用
`scripts/build-official-rootfs.sh`：

1. 查询 FriendlyWrt GitHub Releases，下载最新非草稿发行版中的 R3S
   `images-R3S-Series-FriendlyWrt-*.tgz` 镜像包；文件名取自官方资源列表。
   若 GitHub 提供资源 `digest`（`sha256:...`）则按该值校验，否则确认下载结果是非空 gzip tar 包。
   然后按解压结果定位含 `kernel.img`、`uboot.img`、`rootfs.img` 的镜像目录
2. 保持官方 `rootfs` **1280 MiB**（`0x00280000` 扇区），动态解析 `parameter.txt` 中的分区偏移，把 `userdata:grow`（挂载为 `/overlay`，LuCI「磁盘空间」）扩到 **5 GiB / 5120 MiB**（可通过 `USERDATA_GIB` 调整，范围 1–32），尾部分区必须是 `opt:grow`，并据此计算 `RAW_SIZE_MB`。官方内核必须是 6.1.x，OpenWrt 系列必须是 25.12，否则构建直接失败
3. `scripts/remove-official-services.sh` 按已安装 apk 数据库匹配并卸载这些预装服务
   及其 LuCI / i18n 包：Aria2、动态 DNS、硬盘休眠、带宽监控、Watchcat、Adblock、
   miniDLNA、网络共享（samba4 / ksmbd / wsdd2）、SmartDNS、UPnP，以及
   非中文 `luci-i18n-*` 多语言包、无用的 Wi-Fi 守护/固件（保留板载有线 `r8169-firmware`）、
   PPP/3G/QMI/Mesh、SQM、`owut`/`strace` 与多余主题（含 Argon，保留 `bootstrap`）。
   `ppp` / `ppp-mod-pppoe` 会卸载；`luci-proto-ppp` 因 `luci-light` 硬依赖而保留，
   但会删掉它提供的 LuCI 协议前端文件（`pppoe.js` / `ppp.js` / `pppoa.js` / `pptp.js` / `l2tp.js`，
   以及 `proto_ppp.lua` / `proto_pppossh.lua`），避免界面出现不可用的 PPPoE/PPP 选项。
   后续用户态升级若因升级 `luci-proto-ppp` / `luci-compat` 把这 7 个文件写回，会在升级后再删一次。
   卸载后继续清掉残留的 `/etc/config`、`/etc/uci-defaults`、`/etc/init.d`、
   `/etc/hotplug.d` 和 LuCI 菜单，并 `apk del` 只被这些服务依赖的孤立库
   （例如 minidlna 的媒体库、samba 的 avahi/dbus）。
   网络工具 `ip-full`、`tc-tiny`、`iptables-nft`、`xtables-nft` 以及
   `gawk` / `coreutils-sort` 会保留，避免 `/sbin/ip`、`/sbin/tc`、`/usr/sbin/iptables`、
   `/usr/bin/awk`、`/usr/bin/sort` 变成悬空符号链接。
   ttyd、统计（`luci-app-statistics`/`collectd`）、Alpha、eMMC、防火墙、Docker 相关包以及后续注入的
   OpenClash / Lucky / AdGuard Home 等不会被匹配。
4. 写入首次启动网络默认值：`br-lan` 桥接 `eth0`，LAN 地址 **`192.168.2.254/24`**；`wan` / `wan6` 使用 `eth1`（`dhcp` / `dhcpv6`）
5. 确认官方内核为 6.1.x、OpenWrt 系列为 25.12 后：仅在 `kmod-inet-diag` 未安装且内核树确含 `inet_diag.ko*` 时生成匹配版本的假包；预置 OpenClash Mihomo Smart 核心和 GeoIP / GeoSite；克隆 `sd-fuse_rk3566` 的 `kernel-6.1.y` 分支
6. `scripts/inject-prebuilt.sh` 从 OpenWrt 官方 `packages-25.12`
   （`https://downloads.openwrt.org/releases/packages-25.12/aarch64_generic`）
   注入核心包，并通过 GitHub Releases API 自动拉取最新
   **Lucky 3.x**（`FloatingDream528/luci-app-lucky` 正式版）、
   **Alpha 主题 + 配置插件**（`derisamedia/luci-theme-alpha`）、
   **Aurora 主题**（`eamonxg/luci-theme-aurora` 正式版）、
   **OpenClash**（`vernesong/OpenClash`）与
   **rtp2httpd**（`stackia/rtp2httpd`，含 `aarch64_generic` 主程序和 LuCI），
   全部按官方 `digest` 校验 SHA-256
   （可选环境变量 `LUCKY_TAG` / `ALPHA_TAG` / `AURORA_TAG` /
   `OPENCLASH_TAG` / `RTP2HTTPD_TAG` 手动固定版本）。
   `vlmcsd` / `luci-app-vlmcsd` / `luci-i18n-vlmcsd-zh-cn` 不在 OpenWrt
   官方源中，仅这 3 个 apk 按精确文件名从 ImmortalWrt `packages-25.12`
   拉取并用该源 `sha256sums` 校验；ImmortalWrt 不会写入路由器运行时软件源。
   官方 rootfs 路径下不做版本钉死，但注入后审计包清单：只许新增，不许替换底包。
7. `scripts/upgrade-security-packages.sh` 按 OpenWrt 25.12.7
   （2026-12-21）公告升级已安装的用户态包：`uhttpd` /
   `uhttpd-mod-ubus` ≥ `2026.11.05~93b05e0b`，以及当前的
   `dnsmasq-full`（或 `dnsmasq`）和 `odhcpd-ipv6only`（或 `odhcpd`）。
   包从 OpenWrt 官方 `packages-25.12` 按精确文件名拉取，空软件源本地安装，
   不替换 `libc`、`kernel`、`base-files` 或 kmod。官方镜像上的
   `busybox`（带友善的 `blkid`/`losetup`）和 `procd`（`sbin/init`）保持不动。
   官方预装的 `hostapd` / `wpa-supplicant` 会在第 3 步作为无用 Wi-Fi 守护卸载。
8. `scripts/upgrade-safe-userspace.sh` 从官方 `distfeeds.list` 抽出仅含
   `base` / `packages` / `luci` / `routing` 的临时源（不含
   `targets/rockchip/armv8/packages`；缺任一源则失败），按当前 rootfs
   动态计算保护名单后执行 `apk upgrade --ignore <protected...>`：
   内核/固件/`kmod*`、友善硬件与启动包（含 `busybox`、`luci-mod-system`）、
   核心运行库、FriendlyElec 定制包、注入的第三方包，以及任何拥有
   `/boot`、`/lib/modules`、`/lib/firmware`、`/etc/board.d`、
   `/lib/upgrade/platform.sh` 文件的已安装包均不升级。其余已安装包
   （含 `netifd`、`ucode*`、`rpcd*`、除 `luci-mod-system` 外的 `luci*`、
   库与 CLI 工具）自动升级。升级前 `--simulate` 只允许 `Upgrading`；
   升级后审计包集合、版本、保护文件、断链与 QEMU 运行，并确认保护名单之外
   已无剩余可升级包。保护名单只用于本次构建命令，不把整份名单写入
   `/etc/apk/world`。
   升级完成后再次删除被 `luci-proto-ppp` / `luci-compat` 写回的 7 个 PPP
   LuCI 前端文件，并清理 `*.apk-new`。
9. `scripts/relocate-luci-wireguard.sh` 把 `luci-proto-wireguard` 的菜单
   从状态页改到 **服务 → WireGuard**；并在 `/etc/apk/world` 中将
   `busybox`/`procd`/`procd-seccomp`/`procd-ujail`/`netifd`/`luci-mod-system`
   锁死在官方版本，若其中任一包缺失则构建失败。`luci-mod-system` 必须钉死，
   否则路由器上执行 `apk upgrade` 会从上游 OpenWrt 覆盖友善定制的
   `flash.js`（把固件刷写重定向到 eMMC Tools，保护 10 分区 eMMC 布局）。
   同时注释掉 `distfeeds.list` 中不兼容的上游
   `targets/rockchip/armv8/packages` 源（该源提供面向 6.12 内核的 kmod /
   `base-files`，与友善 6.1 内核不合；`iptables-nft` 等工具已预装，不依赖该源）。
   若 `distfeeds.list` 或目标源行缺失，构建失败。
10. 用友善官方 `sd-fuse` 重新打包 SD 镜像。`rootfs.img` 按官方 1280 MiB
   重建（补足 inode，并确认仍是 sparse）。官方 `userdata.img` 仍是 200 MiB
   文件系统；首次启动时 FriendlyWrt 会把 overlay 扩到 `USERDATA_GIB`（默认 5 GiB）
   的 `userdata` 分区。`RAW_SIZE_MB` 按新的 `opt` 起始位置计算，默认布局下为 8192，
   保证打包镜像在 `opt` 起始位置之后仍有空间。

## 预装软件

| 软件 | 包 | 来源 |
|---|---|---|
| OpenClash | `luci-app-openclash` + Ruby 依赖，核心/Geo 预置 | `vernesong/OpenClash` Releases（`OPENCLASH_TAG` 可覆盖）+ OpenWrt 官方源 Ruby + vernesong 核心 |
| AdGuard Home | `adguardhome` + `luci-app-adguardhome` | OpenWrt 官方 25.12 源 |
| Lucky | 最新正式版 `lucky-3.x` + `luci-app-lucky` + 中文包 | `FloatingDream528/luci-app-lucky` Releases（`LUCKY_TAG` 可覆盖）+ sha256 digest |
| WireGuard | 官方内核已带 `wireguard.ko`；`wireguard-tools` / `luci-proto-wireguard` 预编译 | 官方镜像 + OpenWrt 官方源 |
| rtp2httpd | `rtp2httpd` + `luci-app-rtp2httpd` + 中文包 | `stackia/rtp2httpd` Releases（`RTP2HTTPD_TAG` 可覆盖） |
| vlmcsd | `vlmcsd` + `luci-app-vlmcsd` + 中文包 | ImmortalWrt `packages-25.12` 单包拉取（官方 OpenWrt 源无此包） |
| 其它 | 最新 **Alpha**（含配置插件）、最新 **Aurora** 主题、ttyd、git、vim 等（已移除 Argon） | OpenWrt 官方源 + GitHub Releases（`ALPHA_TAG`/`AURORA_TAG` 可覆盖） |

路由器运行时 `/etc/apk/repositories.d/distfeeds.list` 使用友善官方镜像自带的
OpenWrt 官方源（`downloads.openwrt.org`），并注释掉不兼容的
`targets/rockchip/armv8/packages`。注入与安全补丁使用
`https://downloads.openwrt.org/releases/packages-25.12/`。
安全补丁步骤从该源取 `uhttpd`、`dnsmasq`、`odhcpd` 的 25.12.7 修复版本。

注意 DNS 链路：OpenClash 与 AdGuard Home 都想接管 53 端口。
建议二选一作为 DNS 入口，例如 AdGuard Home 做上游过滤、
OpenClash 只做分流，或反过来，不要两个同时劫持 53。

分区布局：rootfs 1280 MiB（1.25 GiB）、userdata（`/overlay`）5 GiB、`opt:grow`。

## 构建

1. Fork 本仓库（或把本仓库推到你自己的 GitHub 账号下，仓库名 `r3swrt`）
2. 打开 Actions → **Build r3swrt from official rootfs** → Run workflow
3. 等待完成（约 5 分钟，超时上限 30 分钟），固件发布到 Releases：
   - `R3S-Series-r3swrt-official-25.12.img.gz`：TF 卡 / eMMC 全量镜像
   - `images-R3S-Series-r3swrt-official-25.12.tgz`：eMMC 升级包
   - `SHA256SUMS.txt`：校验和

本地打包（需要 root、qemu-user-static、e2fsprogs、android-sdk-libsparse-utils）：

```
sudo -E bash scripts/build-official-rootfs.sh
```

脚本会请求 GitHub Releases API 解析最新底包。本地若遇到未认证速率限制，可先导出
`GITHUB_TOKEN`。产物写到 `artifact/`，其中只有 `.img.gz`、`.tgz` 和 `SHA256SUMS.txt`。

## 刷机与默认信息

- 默认后台：`192.168.2.254`（友善官方默认 192.168.2.1）
- 网口：LAN 为 `eth0`（`br-lan`），WAN 为 `eth1`
- 账号：`root`，密码：`password` —— **首次登录立即修改**
- 全量刷机：解压 `img.gz` 后写 TF 卡启动，或按友善官方 Wiki 用
  RKDevTool / eflasher 写 eMMC
- 小版本升级：用 `images-*.tgz` 在后台升级；跨大版本请备份配置后全量刷
- 普通 R3S 与 R3S-LTS 共用 RK3566 镜像系列，刷前仍请核对官方 Wiki
  对你硬件版本的说明

## 仓库结构

```
.github/workflows/build-official-rootfs.yml  基于官方镜像打包（不编译内核）
scripts/build-official-rootfs.sh             下载官方镜像、调整 userdata 分区、注入、重打包
scripts/remove-official-services.sh          注入前卸载不用的预装服务
scripts/inject-prebuilt.sh                   注入预编译 apk
scripts/upgrade-security-packages.sh         升级 25.12.7 安全公告涉及的用户态包
scripts/upgrade-safe-userspace.sh            按动态保护名单升级其余用户态包
scripts/relocate-luci-wireguard.sh           把 WireGuard LuCI 菜单移到服务
.gitignore                                   忽略构建产物
```

## 许可

构建流程基于友善官方 FriendlyWrt 25.12 镜像；各软件包遵循其上游许可
（OpenClash、Lucky、AdGuard Home 等）。固件仅供个人使用。
