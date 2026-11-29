# 纯净打印 / Pure Print

一个**独立开发、无广告、无账号、无云端上传**的局域网打印工具。支持 Android 与 Windows 桌面端，用同一套 Dart 代码完成「文件 → 页面光栅化 → 客户端拼版 → IPP 直连打印机」。

本项目基于公开标准自行实现：IPP (RFC 8011)、mDNS (RFC 6763)、AirPrint 光栅打印流程。**不包含任何商业打印应用的代码、dex/so、界面布局、图标、文案、商标、私有 SDK、密钥或服务端接口**，也不隶属于任何打印机厂商。

---

## 下载安装包

二进制安装包**不放在 Git 仓库里**（`dist/` 已 gitignore），统一发布在 [GitHub Releases](https://github.com/pfzl2001/pure-print/releases)：

- **Windows x64**：下载 `pure_print-windows-vX.Y.Z-x64.zip`，解压后直接运行 `pure_print.exe`，无需安装。
- **Android**：下载 `pure_print-vX.Y.Z-arm64.apk`（仅 arm64-v8a），安装时需允许「未知来源」。

每个 Release 附带 `SHA256SUMS.txt`，可用 `sha256sum -c SHA256SUMS.txt` 校验。APK 自 v1.8.4 起使用正式签名（`CN=pfzl2001`，证书 SHA-256 `1129DCAE…B2676CF3`）；从 v1.8.0–v1.8.3 的调试签名升级必须先卸载旧版。

### 应用内更新（国内源优先）

Android 版在「关于与法律声明」页提供**检查更新**，采用**双源自动切换**：

1. **国内加速源**（默认优先）：从 WorkBuddy 托管的静态站点读取 `version.json` 与 APK，国内网络直连、无需代理。
2. **GitHub Releases**（自动回退）：国内源不可达时自动切换，保持与源码发布渠道一致。

国内下载入口：<https://pure-print-mirror.app.workbuddy.host/?sharecode=QO4GAJMX7H>（含 Windows 版）。

该镜像由 WorkBuddy 托管的静态目录 `pure-print-mirror` 提供，**每次发版后需要重新发布一次**（整目录覆盖，链接不变），并重新核对 `version.json` 里的 SHA-256 与实际下载文件一致。

> 镜像定位是**国内加速通道，不是归档**：官方未承诺永久有效，也没有 SLA；平台侧调整或主动下线都会使链接失效。权威存档始终是 GitHub Release 与本地 `dist/` 目录，镜像失效时 App 会自动回退到 GitHub。

APK 下载到应用私有缓存，按发布提供的 SHA-256 校验通过后，经 FileProvider 授权由系统安装器安装；已下载且校验通过的文件会复用。Windows 版同样能检查最新版本，但只展示发布页链接，不会自动下载安装。

> 检查更新需要当前 WiFi 能访问互联网。App 为保证局域网打印稳定，会把进程绑定到 WiFi；若该 WiFi 仅用于连接打印机而无外网，检查更新会失败并给出提示，切换到可上网的网络后重试即可。

如需自行构建，见下方「构建」章节。

---

## 主要功能

| 类别 | 能力 |
|---|---|
| 文件 | PDF、JPG/PNG/WebP/BMP/GIF、Word `.docx`、Excel `.xlsx`；多文件按顺序合并为连续排版 |
| 导入 | 文件选择、Android「分享到 / 用其他应用打开」、Windows 整窗拖放（支持拖入文件夹递归展开、格式过滤、去重） |
| 设备 | mDNS 自动发现 `_ipp._tcp`、手动输入 IP/端口、能力探测、设备状态与墨量查询 |
| 打印 | IPP `Print-Job` 直连；份数、彩色/黑白、双面、纸张；系统打印服务兜底；导出排版 PDF |
| 扫描 | **标准 eSCL / AirScan（Mopria）**：mDNS 发现 `_uscan._tcp` / `_uscans._tcp`、读取能力、设置分辨率/色彩/格式、平板扫描；结果可预览、保存/分享、直接送去打印；**设置自动记忆、可随时取消、显示接收进度、扫描期间屏幕常亮防息屏断网**。**不需要任何厂商 SDK** |
| 版式 | A4/A3/A5/Letter/4×6/自定义纸张、横竖方向、自定义网格、页边距/格间距 mm、完整显示 / 铺满裁切、内容缩放 %、上下位置 %、每格边框、渲染 DPI |
| 页面选择 | 页码范围（如 `1-3,5`、`2-`）、奇数页 / 偶数页 / 全部、逆序输出（便于手动双面） |
| 预览 | **按需触发**：预览区内直接点「生成预览」，首张即时显示、其余逐张流式追加；生成中可随时取消，生成后可原地重新生成；72dpi 缩略图 + 后台 isolate 拼版 |
| 其他 | 默认设置持久化、**扫描设置记忆（可恢复默认）**、打印历史（仅本机）、关于与法律声明、完整第三方许可证清单 |

> 预览与打印使用**同一套版式代码**，仅光栅化精度不同：预览 72dpi，打印按设置（默认 200dpi）全分辨率重新渲染全部页面。因此「不预览直接打印」也是完整功能路径。

---

## 预览性能设计

早期实现会在进入设置页时把整份文档按 200dpi 全量解码、在主 isolate 同步拼版，多页 PDF 会造成明显卡顿。当前实现：

1. **按需**：打开页面不渲染任何内容，由用户点击按钮触发，可取消。
2. **低分辨率**：预览 72dpi（A4 约 595×842px），足以覆盖显示区域，像素量约为 200dpi 的 1/7.7。
3. **流式 + 增量**：页引用只持有文档字节与页码；逐页渲染成 JPEG 字节，后台 `Isolate.run` 完成解码/缩放/合成/编码；首张完成即回调给 UI，后续逐张追加。峰值内存与单张纸的页数相关，不再随文档总页数增长。
4. **限量**：预览最多 20 张，超出的部分不生成（打印仍输出全部）。
5. **局部刷新**：预览与日志使用 `ValueNotifier` 局部重建，`Image.memory` 指定 `cacheWidth` 按显示尺寸解码。

实测（24 页 A4，Windows release exe）：

| 指标 | 优化前（全质量全量） | 当前 |
|---|---|---|
| 首张可见 | ~19.4 s | **~0.11 s** |
| 全部预览完成 | ~19.4 s | ~2.2 s（20 张） |
| 预览数据体积 | 7,375 KB（24 张） | 1,417 KB（20 张） |

---

## 自动发版

`.github/workflows/release.yml` 配置了 GitHub Actions，**推送 `v*` tag 即自动构建并发布 Release**：

```bash
git tag v1.8.1
git push origin v1.8.1
```

流水线包含三个 job：

1. `build-android`（ubuntu-latest）：JDK 17 + Flutter 3.50.0 → 静态分析、三组回归测试 → `flutter build apk --release --split-per-abi --target-platform android-arm64`。
2. `build-windows`（windows-latest）：预下载两版 pdfium → `tool/patch_windows_plugins.py` 修补插件 CMake（避免 `pdfx` 与 `printing` 的 `download_project` 前缀冲突）→ `flutter build windows --release` → 打包便携 zip。
3. `publish`：汇总两个产物、生成 `SHA256SUMS.txt`、创建 Release 并上传。

也可以到 Actions 页面手动运行 `Release` workflow：默认 `publish=false`，**只构建、不发布**（用于验证 CI）；需要发布时把 `publish` 设为 true 并填写 `test_tag`。

> 普通的 `git push`（不带 tag）**不会**触发发版，只更新源码。

## 构建

### 环境

- Flutter 3.50.x / Dart 3.14.x
- Android：JDK 17、Android SDK Platform 35/36
- Windows：Visual Studio Build Tools 2022、*Desktop development with C++* 工作负载、CMake、Windows SDK
- 国内网络可设置 `PUB_HOSTED_URL=https://pub.flutter-io.cn`、`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn`

### Android（仅 arm64）

```bash
flutter pub get
flutter build apk --release --split-per-abi --target-platform android-arm64
```

产物：`build/app/outputs/flutter-apk/app-arm64-v8a-release.apk`。
项目刻意不产出 `armeabi-v7a` / `x86_64` 包。注意 Flutter Gradle 插件会覆盖手写的 `defaultConfig.ndk.abiFilters`，请通过构建参数控制 ABI。

### Windows

```bash
flutter pub get
flutter build windows --release
```

产物目录：`build/windows/x64/runner/Release/`（含 `pure_print.exe`、插件 DLL、`data/`）。

两个已知的构建期问题及处理：

- `pdfx` 与 `printing` 插件会在 CMake configure 阶段各自下载不同版本的 pdfium，且默认共用同一个 `download_project` 前缀而互相冲突。仓库提供 `tool/patch_windows_plugins.py`（幂等）：在 `flutter pub get` 之后执行它会修补 pub cache 中两个插件的 `windows/CMakeLists.txt`，并支持用 `PUREPRINT_LOCAL_PDFIUM` / `PUREPRINT_LOCAL_PDFIUM_PRINTING` 指向预下载的 tgz。CI 已自动执行该脚本。
- 中文 Windows（代码页 936）下插件源码可能触发 C4819 并被 `/WX` 升级为错误。项目 `windows/CMakeLists.txt` 已添加 `/utf-8 /wd4819`，并固定 `CMAKE_INSTALL_PREFIX` 到构建目录，保证运行包自包含。

### 自检（真实 Windows exe，端到端）

```bash
cd build/windows/x64/runner/Release
PUREPRINT_SELFTEST=1 PUREPRINT_OUT=D:\_pp_out PUREPRINT_HOST=192.168.1.100 pure_print.exe
```

结果写入 `$PUREPRINT_OUT/selftest_result.txt`，末尾为 `SELFTEST_OK`。常用环境变量：

| 变量 | 说明 |
|---|---|
| `PUREPRINT_HOST` / `PUREPRINT_PORT` | 实机打印机地址；**不设置则跳过实机探测**，仓库内不内置任何私有网络地址 |
| `PUREPRINT_SKIP_PRINT=1` | 只探测设备状态，不实际出纸 |
| `PUREPRINT_PRINT_XLSX=1` | 出一张中文 Excel 表头测试页，验证字体渲染 |
| `PUREPRINT_OUT` | 自检输出目录 |

纯 Dart 回归测试：

```bash
dart analyze lib
dart run tool/test_layout.dart        # 版式
dart run tool/test_drop_files.dart    # 拖入整理
dart run tool/test_office_font.dart   # 办公文档中文渲染
```

`tool/generate_notices.py` 可依据 `pubspec.lock` 重新生成 `assets/licenses/THIRD_PARTY_NOTICES.txt`。

---

## 目录结构

```
lib/
  ipp/           IPP/1.1 客户端（RFC 2817 TLS 升级、双层 HTTP 响应解析、Print-Job、状态查询）
  discovery/     mDNS 发现与手动添加
  scan/          eSCL/AirScan 扫描客户端、mDNS 发现、结果落盘与系统分享
  print/         渲染管线、版式拼版、页码范围、文件类型、拖入整理、系统打印
  office/        docx/xlsx → PDF 简化转换（zip + xml 解析）
  ui/            移动端设置页、Windows 三栏工作台、共享版式控件、关于/历史
  storage/       本地持久化（SharedPreferences）
  share/         Android 分享导入
  dev/           Windows exe 端到端自检
assets/          中文字体、第三方许可声明
```

## 协议适配说明

部分 Epson 机型的嵌入式 IPP 服务要求 RFC 2817 就地 TLS 升级：明文 `OPTIONS *` + `Upgrade: TLS/1.0` → `101 Switching Protocols` → 同一连接 TLS 握手 → IPP POST；响应还包含外层 UPnP 与内层 IPP 两层 HTTP 头。客户端已按实测行为适配，但**不同机型固件差异较大**，不保证兼容所有设备。

`.docx` / `.xlsx` 采用简化解析（文本、表格、段落顺序）生成 PDF，**不追求与 Office/WPS 像素级一致**；复杂版式请先用 Office 导出为 PDF 再打印。

### 扫描：标准 eSCL / AirScan

扫描走公开标准 **eSCL 2.9（Mopria Certified Scan 1.5）**，不依赖任何厂商私有 SDK 或二进制：mDNS 发现 `_uscan._tcp` / `_uscans._tcp`，读取 TXT 中的 `rs` 资源路径（本机实测为 `eSCL`），经 HTTPS（自签证书需放行）依次调用 `ScannerCapabilities`、`ScannerStatus`、`ScanJobs`、`NextDocument`，完成后 `DELETE` 清理任务。

已在 **EPSON L3350 Series** 实机端到端验证：100/200/300/600/1200 dpi、`BlackAndWhite1`/`Grayscale8`/`RGB24`、`image/jpeg`/`application/pdf`、平板（Platen）A4 全幅。该机型的 `_uscan` 服务实际指向 `:443` 且只接受 HTTPS，因此客户端会按 scheme/port 组合做候选回退，不能只按服务类型判断。

**分辨率档位**：设备能力集会报出 100/200/300/600/1200，但界面只开放 **200 / 300 / 600** 三档（`快速` / `标准` / `高清`），与厂商官方 App 的扫描设置一致 —— 100 dpi 扫文字明显发虚，1200 dpi 单页输出可达十余 MB、在流式传输下几乎必然中断。实际选项取「设备支持 ∩ 推荐档位」，设备一档都不支持时退回它自己报的列表；默认 300 dpi。

**流式响应兼容**：部分机型（实测 L3350）的 `NextDocument` 以 `Transfer-Encoding: chunked` 边扫描边返回，图像数据发完后**既不发送终止块、也不关闭连接**，标准 HTTP 客户端会一直挂起到超时。客户端改为在原始 socket 上自行发 HTTP、增量解析 chunk，并以 JPEG 的 `FFD9` / PDF 的 `%%EOF` 作为文档结束标记；同时按分辨率放宽兜底超时、显示接收进度、提供「取消扫描」，并在结束时重试 `DELETE` 清理任务（残留任务会让下次创建任务返回 503）。200dpi 彩色 A4 全幅实测耗时波动可达数分钟，属正常现象。

**失败怎么判定**：eSCL 不返回总大小，也没有「进度百分比」这种字段，所以成功与否只看一件事 —— **有没有收到文件结束标记**。收不到时由两层机制兜底：

1. **数据停滞检测**（主判据）：每收到一批字节就重置计时，超过阈值（≤200dpi 为 120 秒、300dpi 150 秒、≥600dpi 240 秒）仍无新数据就立即报错并释放连接，提示已收到多少 KB。阈值之所以给得这么宽，是因为实测该机型相邻两批数据的间隔最长可达 93 秒 —— 太短会把「慢」误判成「断」。
2. **兜底总超时**：按分辨率 300 / 420 / 600 / 900 秒，防止极端情况下无限等待。

另外**连接被对端提前关闭时会校验完整性**：若已收到的字节里没有结束标记，一律判定为截断并丢弃，不再把半张图当成功保存（这是旧版本的一个隐患）。

**进度条**：eSCL 不提供进度，界面上的百分比是估算的 —— 取「已接收字节 ÷ 按像素数估算的总量」与「按耗时的渐近曲线」两者较大值，并夹在 2%–95% 之间，保证进度条始终在动、又不会在数据没收完时就跑到 100%。

**屏幕常亮**：一页高分辨率扫描要几十秒到几分钟，中途息屏会进入 Doze / App Standby，WiFi 射频降功率、TCP 长连接被回收，表现就是「扫描仪停止发送数据」。扫描期间通过窗口级 `FLAG_KEEP_SCREEN_ON` 顶住常亮（不申请权限、不改系统亮度），结束/取消/离开页面时自动放开。

**模拟设备回归测试**：`tool/test_escl_failure.dart` 用本地假 eSCL 服务端复刻「正常 / 中途断连 / 数据停滞」三种情况，不依赖真机即可验证上述判定：
`dart --packages=.dart_tool/package_config.json tool/test_escl_failure.dart ok|truncate|stall`

**设置记忆**：分辨率、色彩模式、输出格式、内容类型与压缩系数保存在本机 `SharedPreferences`，下次进入扫描页自动恢复，并先按当前扫描仪能力校验合法性；「恢复默认」可一键还原。

也可在项目根目录用纯 Dart 诊断脚本验证：`dart --packages=.dart_tool/package_config.json tool/escl_probe.dart <打印机IP> [--scan]`（不带 `--scan` 时只读能力，不触发扫描）。

---

## 隐私与权限

- 文件全程在本机处理，打印数据仅发往用户自己填写的局域网打印机 IP，**不经过任何第三方服务器**。
- 无广告 SDK、无统计埋点、无账号体系、无云端上传。
- Android 权限仅 `INTERNET`、`ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_MULTICAST_STATE`、`REQUEST_INSTALL_PACKAGES`（应用内更新安装 APK 所需）。
- 默认设置与打印历史保存在本机 `SharedPreferences`。
- 扫描数据同样只发往用户自己选择的局域网扫描仪；扫描件保存在 App 私有缓存 `cacheDir/scans/`，通过 `FileProvider` 授权给系统分享面板，**不申请外部存储权限、不写入公共目录、不上传**。
- **手动按 IP 添加的打印机不落盘**：只保存在本次运行内存，退出应用后自动清除；移动端列表内可单独移除，桌面端 IP 输入框提供清除按钮。仅 mDNS 自动发现的设备会记录「上次使用」以便快速选中。移动端没有可靠的「应用退出」回调，因此采用不持久化而非退出时清理，效果等价且不会漏。

## 商标与法律声明

- IPP / mDNS / AirPrint / eSCL(AirScan) / Mopria 等为公开标准；AirPrint、Mopria、Epson 及各打印机品牌名称与商标归各自权利人所有。
- 本项目仅实现协议互操作，**不是任何厂商的官方产品**，也未提供官方背书。
- 未使用任何第三方商业打印应用的代码、资源、界面、文案或商标；未绕过任何会员、授权或服务端校验。
- 软件按「现状」提供，不附带适销性或特定用途适用性的担保。公开发布或商用前请自行补充隐私政策、应用商店合规材料并进行正式法律审查。

## 许可证

本项目源代码采用 **Apache License 2.0**，见 [LICENSE](LICENSE)。

第三方依赖（含传递依赖）的许可证全文由 `tool/generate_notices.py` 汇总在 [assets/licenses/THIRD_PARTY_NOTICES.txt](assets/licenses/THIRD_PARTY_NOTICES.txt)，涵盖 MIT、BSD-3-Clause、Apache-2.0、MPL-2.0 等。

随附中文字体 `DroidSansFallbackFull.ttf` 取自 AOSP `platform/frameworks/base` 的 `android-4.4.4_r2` 标签，Apache-2.0，文件字节与上游一致（SHA-256 见许可声明文件）。
