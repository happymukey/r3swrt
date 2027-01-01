# r3swrt

NanoPi R3S (RK3566) 专用固件：**友善官方硬件底层 + 指定软件包**，
用 GitHub Actions 云编译。

## 设计原则

1. **硬件底层严格使用友善官方配置，不改一处**
   - 构建系统：[friendlyarm/Actions-FriendlyWrt](https://github.com/friendlyarm/Actions-FriendlyWrt)
     （调研时 commit `49ede54231e024a7ba10451c52b33b1c5f6eb21f`，2026-10-14）
   - 源码清单：`friendlyarm/friendlywrt_manifests` 的 `master-v25.12` 分支
     `rk3566.xml`，即官方的 kernel-rockchip（`nanopi6-v6.1.y`）、
     uboot-rockchip、rkbin、`device/friendlyelec/rk3566/base.mk`、sd-fuse
   - 本仓库只做三件事：裁剪编译配置、追加软件包选择片段
     `configs/rockchip/07-r3swrt`（只编译基础系统和厂商内核模块），
     并在打包阶段把用户态软件以预编译 apk 注入 rootfs
     （`scripts/inject-prebuilt.sh`，分层方案见下）
2. **与 YAOF 的关系**：[QiuSimons/YAOF](https://github.com/QiuSimons/YAOF)
   （调研时 commit `cabe88e4112c0ff1096c0277f9147bbb70bba7d1`，2026-12-21）
   是基于 OpenWrt 官方 ImageBuilder 的组装方案，内核与设备树走上游，
   与「严格友善官方硬件底层」冲突，所以本项目不采用它的构建方式，
   只参考它的包选择思路（现代 LuCI、中文环境、按设备出固件）。
   需要 YAOF 风格固件时请直接用 YAOF 的 R3S Release。

## 预装软件

分层方案（2026-12-31）：基础系统与内核模块自编（厂商 6.1 内核），
用户态软件拉预编译 apk 注入，避免 Go/Ruby 等重包拖慢编译到超时。

| 软件 | 包 | 来源 |
|---|---|---|
| OpenClash | `luci-app-openclash` + Ruby 依赖，核心/Geo 预置 | ImmortalWrt 25.12 源 + vernesong 核心 |
| AdGuard Home | `adguardhome` + `luci-app-adguardhome` | ImmortalWrt 25.12 源 |
| Lucky | `lucky` + `luci-app-lucky` | wukongdaily/apk 锁定版本 + sha256 |
| WireGuard | `kmod-wireguard` 自编，`wireguard-tools`/`luci-proto-wireguard` 预编译 | 厂商内核 + ImmortalWrt 源 |
| OpenVPN 服务器 | `openvpn-openssl`、`openvpn-easy-rsa`、`luci-app-openvpn-server` | ImmortalWrt 25.12 源（不用 OpenWrt 官方源，避免换掉底包库） |
| 其它 | Aurora/Argon 主题（不含配置插件）、rtp2httpd、vlmcsd、ttyd、git、vim 等 | ImmortalWrt 源 + 锁定 apk |

自编范围只剩官方底包和必须跟着 6.1 内核走的 kmod（tun、nft-tproxy、
inet-diag、wireguard）。其余用户态一律用现成 apk，编译不再带 Ruby/Go/LLVM。
注入时把已编进 rootfs 的每个包钉死为 `名=版本`，解析依赖只能新增，不能升级
替换 `libc`、`libubox` 这些底包。软件源只用 ImmortalWrt `packages-25.12`
（`aarch64_generic`，easy-rsa 也在这里），不叠加 OpenWrt 官方源。

构建时 `scripts/verify-config.sh` 检查内核模块真的被选中、且注入包
没有被 defconfig 拉回编译；注入后审计包清单，只许新增不许替换基础包。

注意 DNS 链路：OpenClash 与 AdGuard Home 都想接管 53 端口。
建议二选一作为 DNS 入口，例如 AdGuard Home 做上游过滤、
OpenClash 只做分流，或反过来，不要两个同时劫持 53。

`official-rootfs` 分支从友善官方 R3S 25.12 镜像打包，内核 / U-Boot 不动。
注入用户态之前，`scripts/remove-official-services.sh` 会按已安装 apk
数据库匹配并卸载这些预装服务及其 LuCI / i18n 包：Aria2、动态 DNS、
硬盘休眠、带宽监控、Watchcat、Adblock、miniDLNA、网络共享
（samba4 / ksmbd / wsdd2）、SmartDNS、UPnP。卸载后继续清掉残留的
`/etc/config`、`/etc/uci-defaults`、`/etc/init.d`、`/etc/hotplug.d`
和 LuCI 菜单，并 `apk del` 只被这些服务依赖的孤立库（例如 minidlna
的媒体库、samba 的 avahi/dbus）。ttyd、Argon、eMMC、防火墙、Docker
相关包以及后续注入的 OpenClash / Lucky / AdGuard Home 等不会被匹配。
注入完成后，`scripts/relocate-luci-wireguard.sh` 把
`luci-proto-wireguard` 的菜单从状态页改到 **服务 → WireGuard**。
分区布局保持 rootfs 5 GiB、userdata 1536 MiB、`opt:grow`。

## 构建

1. Fork 本仓库（或把本仓库推到你自己的 GitHub 账号下，仓库名 `r3swrt`）
2. 打开 Actions → **Build r3swrt (NanoPi R3S)** → Run workflow
3. 等待完成（基础系统编译约 4 小时量级，打包注入约 1 小时），固件发布到 Releases：
   - `R3S-Series-r3swrt-25.12.img.gz`：TF 卡 / eMMC 全量镜像
   - `images-R3S-Series-r3swrt-25.12.tgz`：eMMC 升级包
   - `SHA256SUMS.txt`：校验和

## 刷机与默认信息

- 默认后台：`192.168.2.254`（与 AutoBuildImmortalWrt friendly 分支一致；友善官方默认 192.168.2.1）
- 账号：`root`，密码：`password` —— **首次登录立即修改**
- 全量刷机：解压 `img.gz` 后写 TF 卡启动，或按友善官方 Wiki 用
  RKDevTool / eflasher 写 eMMC
- 小版本升级：用 `images-*.tgz` 在后台升级；跨大版本请备份配置后全量刷
- 普通 R3S 与 R3S-LTS 共用 RK3566 镜像系列，刷前仍请核对官方 Wiki
  对你硬件版本的说明

## 仓库结构

```
.github/workflows/build-r3s.yml   云编译流程（源自友善官方，收窄到 R3S）
configs/07-r3swrt                 软件包选择片段
scripts/inject-packages.sh           裁剪配置 + 配置片段 + OpenClash 核心
scripts/inject-prebuilt.sh           打包阶段注入预编译 apk
scripts/remove-official-services.sh  官方 rootfs 流程：注入前卸载不用的预装服务
scripts/relocate-luci-wireguard.sh   把 WireGuard LuCI 菜单移到服务
scripts/verify-config.sh             构建前校验编译/注入分工
scripts/build-official-rootfs.sh     基于友善官方镜像打包（不编译内核）
```

## 许可

构建脚本源自友善官方 Actions-FriendlyWrt；各软件包遵循其上游许可
（OpenClash、Lucky、AdGuard Home 等）。固件仅供个人使用。
