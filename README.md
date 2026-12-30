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
   - 本仓库只做两件事：把第三方 LuCI 包放进
     `friendlywrt/package/r3swrt/`，并追加一个软件包选择片段
     `configs/rockchip/07-r3swrt`
2. **与 YAOF 的关系**：[QiuSimons/YAOF](https://github.com/QiuSimons/YAOF)
   （调研时 commit `cabe88e4112c0ff1096c0277f9147bbb70bba7d1`，2026-12-21）
   是基于 OpenWrt 官方 ImageBuilder 的组装方案，内核与设备树走上游，
   与「严格友善官方硬件底层」冲突，所以本项目不采用它的构建方式，
   只参考它的包选择思路（现代 LuCI、中文环境、按设备出固件）。
   需要 YAOF 风格固件时请直接用 YAOF 的 R3S Release。

## 预装软件

| 软件 | 包 | 来源 |
|---|---|---|
| OpenClash | `luci-app-openclash` | vernesong/OpenClash `dev` 分支 |
| AdGuard Home | `adguardhome` + `luci-app-adguardhome` | OpenWrt packages feed + kenzok78/luci-app-adguardhome |
| Lucky | `lucky` + `luci-app-lucky` | gdy666/luci-app-lucky |
| WireGuard | `kmod-wireguard`、`wireguard-tools`、`luci-proto-wireguard` | OpenWrt 官方 feed |
| OpenVPN 服务器 | `openvpn-openssl`、`openvpn-easy-rsa`、`luci-app-openvpn` | OpenWrt 官方 feed |

构建时 `scripts/verify-config.sh` 会逐项检查这些包是否真的被
`.config` 选中，缺任何一个就直接失败，不会产出缺插件的固件。

注意 DNS 链路：OpenClash 与 AdGuard Home 都想接管 53 端口。
建议二选一作为 DNS 入口，例如 AdGuard Home 做上游过滤、
OpenClash 只做分流，或反过来，不要两个同时劫持 53。

## 构建

1. Fork 本仓库（或把本仓库推到你自己的 GitHub 账号下，仓库名 `r3swrt`）
2. 打开 Actions → **Build r3swrt (NanoPi R3S)** → Run workflow
3. 等待完成（全量编译，通常 1.5–3 小时），固件发布到 Releases：
   - `R3S-Series-r3swrt-25.12.img.gz`：TF 卡 / eMMC 全量镜像
   - `images-R3S-Series-r3swrt-25.12.tgz`：eMMC 升级包
   - `SHA256SUMS.txt`：校验和

## 刷机与默认信息

- 默认后台：`192.168.2.1`（友善官方默认值）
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
scripts/inject-packages.sh        注入第三方包 + 配置片段
scripts/verify-config.sh          构建前校验必需包是否选中
```

## 许可

构建脚本源自友善官方 Actions-FriendlyWrt；各软件包遵循其上游许可
（OpenClash、Lucky、AdGuard Home 等）。固件仅供个人使用。
