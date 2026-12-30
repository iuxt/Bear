# Bear

<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Bear Icon">
</p>

<h3 align="center">Bear</h3>

<p align="center">
  <strong>在 macOS 上定时运行脚本、管理后台进程</strong><br>
  手动或按计划运行命令，随时查看执行日志，任务失败时收到系统通知。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-blue?style=flat-square" alt="Platform">
  <a href="https://www.gnu.org/licenses/gpl-3.0.html"><img src="https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square" alt="License"></a>
</p>

<p align="center">
  <a href="https://bear.babudiu.com/"><strong>官网</strong></a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="#脚本通知">脚本通知</a> ·
  <a href="https://github.com/iuxt/Bear/releases">发布记录</a> ·
  <a href="README.md">English</a>
</p>

---

<p align="center">
  <a href="docs/screenshots/zh.png"><img src="docs/screenshots/zh.png" width="900" alt="Bear 主窗口中的项目备份任务、每日调度配置、脚本和执行记录"></a>
</p>

## 功能特色

- **菜单栏常驻** — 后台静默运行，菜单栏随时访问
- **灵活调度** — 指定时间运行一次，或按固定间隔、Cron 表达式重复执行
- **脚本执行** — 内联脚本或本地文件（.sh、.py、.rb、.js）
- **执行日志** — 捕获 stdout/stderr、退出码、执行耗时
- **后台程序管理** — 支持登录时启动、退出后自动重启和按文件大小轮转日志
- **系统通知** — 任务成功或失败时推送 macOS 原生通知（支持按任务配置）
- **Crontab 导入** — 一键导入系统 crontab 任务
- **多语言界面** — 可跟随系统语言，也可在应用内选择简体中文、繁体中文、英语等 11 种语言
- **支持 macOS 26** — 液态玻璃视觉特效，旧系统优雅降级

## 使用指南

### 本地数据库

正式版将任务和执行记录保存在 `~/Library/Application Support/iuxt.bear/default.store`。首次升级旧库时，Bear 会在临时副本上迁移并核对任务和日志 ID，验证成功后再替换数据库。旧库保存在同目录的 `recovery-original-<UUID>/` 中，可能包含脚本、环境变量和历史输出。请妥善保管，日常备份建议使用“导出全部记录”。

### 导入导出

在 **设置 → 导入导出** 或 **文件** 菜单中选择 **导出全部记录**，将所有任务、执行次数、现有执行历史及关联的输出文件保存到一个 `.bearrecords` 文件。请妥善保管，文件未加密，可能包含脚本、环境变量和敏感输出。外部脚本、独立的实时日志和应用偏好设置需要另行迁移。

选择 **导入并还原** 后，先核对任务和执行记录数量。确认后，Bear 会停止当前脚本并替换所有记录。导出时仍在运行的记录会标记为已取消。请只导入可信文件，启用的任务可能自动运行。

导入 crontab 时，Bear 会跳过无法等效迁移的条目，包括用未转义的 % 传入标准输入及使用 @AppleNotOnBattery 的命令。原条目会保留。默认不选中 `@reboot`。手动选中后，任务会在每次打开 Bear 时运行，原系统启动条目也会继续生效。只有任务已保存到磁盘并通过复核后，才能确认注释原条目。数据库恢复模式下无法导入 crontab。

### 后台程序

创建后台进程后，可以在编辑器的“设置”页配置重启策略、日志路径、单文件大小和历史文件数量。

请使用前台模式运行需要托管的程序。若通过 Shell 脚本启动，可用 `exec` 让程序接替脚本。启动脚本退出后，Bear 会清理仍在同一进程组的子进程。自行脱离进程组的程序可能无法被跟踪。自定义日志请选择新文件路径，或使用该服务先前创建的日志。

连续退出时采用指数退避重启：以配置的重启延迟为起点，每次短暂运行后退出，等待时间翻倍，最长 5 分钟（若配置的初始延迟更长，则保留该值）。稳定运行至少 1 分钟后恢复初始延迟。等待重启期间仍可点击“停止”取消重启，手动启动会重新开始退避计时。

详情页和右键菜单中的“开机自启动”开关控制登录系统后是否自动运行该进程；开启时会同时启用 Bear 的开机启动。关闭此进程的开关或 Bear 的开机启动后，即使手动打开 Bear，也不会自动启动该进程。关闭开关不会停止当前进程，运行和停止由对应按钮单独控制。编辑器的“基本”页提供相同的自启动设置。

### 日志文件

定时任务每次执行都会在 `~/Library/Logs/Bear/iuxt.bear/<任务名>/` 下生成一个独立的 `.log` 文件，与“最近执行”中的记录对应。详情页可打开日志文件夹，单条执行记录可在 Finder 中显示对应文件。任务名中不能用于文件夹名称的字符会替换为 `-`。每次执行的日志文件上限为 10 MiB，达到上限时会在文件末尾注明截断。“最近执行”仍会保留一段末尾输出。

对于新执行的定时任务，若能在独立文件中准确定位较长的标准输出或错误输出，数据库仅缓存该路输出末尾最多 8 KiB。查看详情或导出时会校验并读取文件中的对应内容。文件丢失或内容发生变化时，仍可查看缓存的末尾。手动任务、文件写入失败或无法匹配的输出保留原有的每路 512 KiB 上限。

定时任务的“清空日志”会删除已结束执行的 `.log` 文件和“最近执行”记录，并清空界面中的输出；用于调度的累计执行次数保持不变。正在执行的记录会保留，其日志文件原地清空后继续写入新输出。手动任务和后台进程会原地清空日志文件内容（包含轮转文件）。删除执行记录或清理过期日志时，对应文件也会删除。

日志保留天数设为 0 时永久保留。自动清理和清空日志均不改变累计执行次数。单独删除已结束的执行记录时，仅返还本次实际删除的次数。

### 脚本通知

脚本向标准输出写入一行 `@bear:notify` 和 JSON 对象，Bear 就会发送系统通知。必须填写 `title`，`body` 可选。

```bash
echo '@bear:notify {"title":"备份完成","body":"已复制 42 个文件"}'
```

Bear 会从日志中移除这行指令。每次运行最多发送 20 条脚本通知，受全局通知开关控制。

## 系统要求

- macOS 14 (Sonoma) 或更高版本
- Apple Silicon 或 Intel Mac

## 安装

### 下载

发布后可从 [Releases](https://github.com/iuxt/Bear/releases) 下载对应架构的 `.dmg`。若页面为空，请从源码构建。

| 文件 | 架构 |
|------|------|
| `Bear-<version>-arm64.dmg` | Apple Silicon (M1/M2/M3/M4) |
| `Bear-<version>-x86_64.dmg` | Intel Mac |
| `Bear-<version>-universal.dmg` | 同时支持 Apple Silicon 和 Intel Mac |

新发布的标签和 DMG 文件名都使用 [`VERSION`](VERSION) 中的 `major.minor.patch` 版本号。

使用 Apple Development 证书签名的版本在更新时保持相同的签名身份。这些版本未经 Apple 公证，可能被 macOS 拦截。

标记为 **Signed & Notarized** 的 Release 使用 Developer ID 签名并经过 Apple 公证，
拖入“应用程序”后可直接打开。没有 Apple Developer 证书的 ad-hoc 版本首次打开时可能需要
**右键点击 Bear.app → 打开 → 打开**，或执行：

```bash
xattr -cr /Applications/Bear.app
```

### 自动更新

从 1.0.0 升级时，请先手动安装一次带 Sparkle 的新版。之后 Bear 默认每天检查更新，自动下载与当前安装版本架构匹配的安装包，并在退出时安装。可在 **设置 → 关于** 调整检查频率、关闭自动下载或手动检查，也可选择 **Bear → 检查更新**。

发现新版本时，更新窗口会展示 GitHub Release 中的更新日志，最多显示 100 条提交标题。选择 **查看完整提交记录** 可浏览全部变更，选择 **在 GitHub 查看此版本** 可阅读安装指引和补充说明。

### 从源码构建

```bash
git clone https://github.com/iuxt/Bear.git
cd Bear
./build.sh
```

构建需要安装包含 macOS 26 或更高版本 SDK 的 Xcode 或 Command Line Tools。应用仍支持 macOS 14 及以上版本。

脚本会构建本机架构的 Release 版本，退出正在运行的 Bear，安装到 `/Applications/Bear.app`，清理临时文件并自动启动。安装目录不可写时会请求管理员密码。

要让本地构建沿用同一签名身份，运行 `security find-identity -v -p codesigning`，把所选 Apple Development 证书的 40 位指纹单独写入 `.dev-build/signing-identity`（先用 `mkdir -p .dev-build` 创建目录）。该文件不纳入版本控制。环境变量 `BEAR_LOCAL_SIGN_IDENTITY` 可覆盖此设置。未配置时，`./build.sh` 使用临时签名。首次切换签名后可能需要重新授权。

配置好证书后，运行 `python3 scripts/build.py --local-dmg` 可在 `.dev-build/` 下生成本机架构的签名 DMG，保留当前安装和运行的 Bear。此安装包仅用于本地开发，未经公证。

## 官网开发

官网使用 Hugo 渲染，通过 GitHub Actions 自动部署到 GitHub Pages。
本地预览、文案修改和部署方式见[官网开发文档](docs/WEBSITE.md)。

## 开源协议

GPL-3.0 © [iuxt](https://github.com/iuxt)
