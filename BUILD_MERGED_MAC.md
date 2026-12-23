# Virtual Mac on iPad — Merged Edition (`2.2.0beta2-merged`)

本仓库将以下两个分支的核心能力与上游 `1.2.4` 修复合并为单一可编译的独立包（`com.mac.virtual.v2`）：

## 合并特性清单

### 来自 `netsflex/VirtualMacOniPad` (`2.2.0beta2` / `liukaixiang817` `2.0.0beta1`)
- **macOS 27 图形与 GPU 加速栈**：macOS 27 PVG、`MetalSerializer`、`ParavirtualizedGraphicsGPUTask`、着色器编译/转换器缓存与 AIR 归一化（支持 macOS 27 Liquid Glass）。
- **VideoToolbox 硬件编解码**与 HEIC 解码。
- **原生输入体验**：11 寸原生触摸屏（`VZTouchScreenRelay`）与实验性 Magic Trackpad 多点触控（`VZUSBTrackpadRelay`）。
- **磁盘缓存策略**：默认 `Cached` + `Fsync` 磁盘 I/O 加速与开发覆盖项。
- **macOS 26/27 Guest Tools 修复**：Dock 图标缓存修复、`xattr -cr` 防 launchd 隔离拒绝、重启令牌竞态修复、BTAudioHALPlugin 30s 延迟重连补丁（`btaudio_retry.inc`）。

### 来自 `LemomQ/VirtualMacOniPad` (`v1.2.4-clean-pause-timesync-clip` + 上游 `1.2.4`)
- **双向剪贴板与 ControlBridge（vsock :9960）**：
  - 宿主机：`VZControlBridge` 及 Wi-Fi / 蓝牙 / AirDrop / 音量扩展 + 对应权限与 TCC 声明。
  - 来宾端：`vmhostd`、`vmhostctl`、`VMHostControls.app` 菜单栏面板（默认 0.5 秒静默轮询 `changeCount`，无 iPadOS "已从...粘贴" 弹窗刷屏，双向自动同步剪贴板）及可选 `nativecc`。
- **上游 `1.2.4` 锁屏渲染抑制**：锁屏/息屏时安全暂停并移除 Guest 图层，避免 FrontBoard `0x2BAD45EC`（insecure drawing while in secure mode）杀进程。
- **显式后台暂停/恢复 + 恢复自动同步 UTC 时间**：切后台主动 `pauseWithCompletionHandler:`，切回前台自动 `resumeWithCompletionHandler:` 并通过 AppleQEMUGuestAgent 调用 `/bin/date -u` 同步时间（不启用 `location` 后台定位权限）。
- **滚动手感与指针锁增强**：独立触控板/鼠标滚动速度滑块、20° 轴向防斜漂锁定（`VZUIKitScrollAxisFilter`）、帧率合批动量、可选"锁定指针到显示屏"（与 `VZUSBTrackpadRelay` 兼容共存）。
- **SpringBoard 边缘防误触**：全屏运行 VM 时隐藏底边 iPadOS Dock 悬停与顶部多任务三点提示（已适配 `com.mac.virtual` 与 `com.mac.virtual.v2` 两个 Bundle ID）。
- **来宾网络看门狗**：`network-watchdog.sh` + `com.mac.virtual.network-watchdog.plist`。
- **附带可选守护组件**：`VirtualMac/vz/tweak/VZLowPower.m`（锁屏自动低电量）与 `VirtualMac/scripts/vzmemguard/`（内存监控）。

---

## 方式一：GitHub Actions 云端编译（推荐，无需开 Mac）

仓库已内置 [`.github/workflows/build-merged.yml`](.github/workflows/build-merged.yml)，直接在 GitHub 托管的 `macos-15` Runner 上完成全部编译与打包：

1. 在 GitHub 新建一个仓库（建议 Public，可免费使用 macOS Runner；Private 仓库也可用自带额度），将本目录推送到 `main` 分支：
   - 推送后会自动触发 `Build VirtualMac2 Merged (.deb)` 工作流（耗时约 3–5 分钟）。
   - 也可在仓库 **Actions → Build VirtualMac2 Merged (.deb) → Run workflow** 手动触发，勾选 `create_release` 后会自动生成 GitHub Release 并附带直链下载。
2. 构建完成后，在 **Actions → Artifacts** 或 **Releases** 下载：
   - `VirtualMac2_2.2.0beta2-merged_1006_standalone.deb`（主包）
   - `SHA256SUMS` 与 `release-manifest.json`
   - `optional-tweaks/VZLowPower.dylib` + `VZLowPower.plist`（可选锁屏低电量插件）

---

## 方式二：在本地 Mac 上编译

### 1. 环境准备
- macOS + 完整版 **Xcode**（包含 macOS SDK 与 iOS SDK，确认 `xcode-select -p` 指向 `/Applications/Xcode.app/Contents/Developer`）
- **Python 3**（系统自带或 Homebrew）
- **`ldid`**（推荐：`brew install ldid-procursus` 或 `brew install ldid`）

### 2. 一键编译
在仓库根目录运行：

```bash
bash build-on-mac.sh
```

脚本会自动：
1. 检查 `xcrun`、`ldid`、`python3` 与 SDK 路径；
2. 恢复脚本可执行权限；
3. 自动下载并校验 SHA-256 两份上游基础包到 `.upstream-debs/`：
   - `VirtualMac_1.2.4.deb`（SHA-256: `d8765adda6257fa7712aeae126c7992c952f151519375b0224520ecfea50a078`）
   - `VirtualMac_2.0.0beta1_1001.deb`（SHA-256: `853d6a92ead26f0e8cf001d0302f9211db5a676d5260ff4a45e18309e8800ed0`）
4. 运行多语言资源校验（`validate-localizations.py`）；
5. 从源码编译 Guest Tools（含 ControlBridge 双向剪贴板与网络看门狗）、主程序 `VirtualMac`、SpringBoard 插件 `VZKeyboardPassthrough.dylib`、运行时补丁与着色器工具，并打包到 `output/`：
   - `output/VirtualMac2_2.2.0beta2-merged_1006_standalone.deb`
   - `output/SHA256SUMS`
   - `output/release-manifest.json`

如果网络环境受限，也可手动将两个上游 `.deb` 放到仓库根目录或通过环境变量传入：

```bash
UPSTREAM_124_DEB=/path/to/VirtualMac_1.2.4.deb \
UPSTREAM_200_DEB=/path/to/VirtualMac_2.0.0beta1_1001.deb \
bash build-on-mac.sh
```

> 若后续需要重新构建 `output/`，请先删除旧的 `output/VirtualMac2_*.deb`（打包脚本默认拒绝覆盖已有同版本 `.deb`），或传入新的 `--build-number 1007`。

---

## 在 iPad（rootless Dopamine, iPadOS 16.1–16.3.1）上安装

1. **正常关闭正在运行的 macOS 虚拟机**，并在 iPad 多任务中彻底退出旧版 Virtual Mac。
2. 将 `output/VirtualMac2_2.2.0beta2-merged_1006_standalone.deb` 通过 `scp` 传到 iPad（例如 `/tmp/`）。
3. 通过 SSH 登录 iPad，以 root 安装（`com.mac.virtual.v2` 声明了 `Conflicts/Replaces: com.mac.virtual`，会自动替换旧包，**保留 `/var/mobile/Media/VirtualMac/` 下所有现有虚拟机、已安装的 `VZLowPower` 与 `VZMemGuard`**）：

```bash
sudo dpkg -i /tmp/VirtualMac2_2.2.0beta2-merged_1006_standalone.deb
```

4. 执行注销（respring）加载新版 `VZKeyboardPassthrough.dylib`：

```bash
sudo /var/jb/usr/bin/sbreload
```

5. 启动桌面上的 **Virtual Mac 2.2.0beta2-merged**，在虚拟机设置中保持 **Guest Tools** 开启。首次进入 macOS 桌面后，Guest Tools 会自动安装/更新 ControlBridge 与 `VMHostControls.app`（菜单栏出现控制图标后即已启用双向剪贴板自动同步）。

## 验证项

- **GPU / Liquid Glass**：macOS 27 桌面透明玻璃、窗口动画与硬件解码正常。
- **双向剪贴板**：在 iPad 复制文字后 macOS 直接 `Cmd+V`，在 macOS 复制后 iPad 直接粘贴；也可在 macOS 终端执行 `vmhostctl clipboard get` / `vmhostctl ping` 验证。
- **锁屏与时间同步**：切后台/锁屏后在 iPad 查看 `/tmp/virtual-mac-pause.log`，应看到 `VM paused (app in background)`、`VM resumed (app in foreground)` 与 `time sync ok`。
- **滚动与防误触**：在 App 设置里可调"触控板滚动速度"、"鼠标滚动速度"及"将指针锁定到显示屏"。
