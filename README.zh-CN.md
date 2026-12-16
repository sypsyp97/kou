<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/media/island-dark.gif">
    <img src="docs/media/island-light.gif" width="680" alt="Kou 浮层：录音、转写、已粘贴">
  </picture>
</p>
<p align="center"><img src="docs/media/icon.png" width="96" alt="Kou 图标"></p>
<h1 align="center">Kou</h1>
<p align="center">macOS 本地听写。按一个键，说话，文字出现在光标处。</p>
<p align="center"><a href="README.md">English</a></p>

- 语音识别在本机运行，使用 [Qwen3-ASR](https://huggingface.co/Qwen/Qwen3-ASR-1.7B) 和 MLX。音频不离开你的 Mac。
- 支持普通话、英文和中英混说。中文输出为简体字。
- 文字粘贴到当前应用，之后恢复原剪贴板。最近听写保留在内存中，随时一键拷贝。
- 刘海浮层自动跟随当前显示器，显示实时音量和结果，且不抢键盘焦点。

## 系统要求

- Apple 芯片的 Mac
- macOS 14 Sonoma 或更新版本
- [Homebrew](https://brew.sh)
- 3 GB 可用磁盘空间
- 首次设置需要联网

## 安装

### Homebrew

```bash
brew install --cask sypsyp97/tap/kou
```

Homebrew 会同时安装依赖 `uv` 和 `opencc`。

### 手动安装

1. 安装依赖：
   ```bash
   brew install uv opencc
   ```
2. 从 [Releases](https://github.com/sypsyp97/kou/releases) 下载 `Kou-<版本>-arm64.zip`。
3. 解压，把 `Kou.app` 移到 `/Applications`。

### 首次打开

Kou 没有经过 Apple 公证，macOS 会拦下首次打开。运行一次以下命令即可放行：

```bash
xattr -dr com.apple.quarantine /Applications/Kou.app
```

## 设置

1. 打开 Kou，设置窗口会自动弹出。
2. 选择 1.7B 或 0.6B 并下载语音模型（最多 3 GB）。
3. 允许麦克风权限。
4. 可选：允许辅助功能（macOS 27.3+ 也支持按应用授权）以自动粘贴；不授权时快捷键照常工作，转写结果会自动拷贝到剪贴板，按 `⌘V` 粘贴。
5. 在引导窗口里直接试说一句，再点击“开始使用”。

设置完成后，Kou 可离线使用。M1 机型默认使用 0.6B 模型，其他机型默认使用 1.7B 模型。在设置中可随时更换。

## 使用

| 快捷键 | 作用 |
|---|---|
| `fn` `control` | 轻按开始和结束，或长按说话、松手即粘贴（智能模式）。 |
| `option` `space` | 备用快捷键（若与其他应用冲突，可在设置中关闭）。 |
| `esc` | 随时取消正在进行的录音或转写，不触碰剪贴板。 |
| `⌘` `,` | 打开设置（`⌘1` 通用、`⌘2` 词汇、`⌘3` 最近）。 |

在“设置 > 通用”中可更换快捷键（`fn + control`、`⌥ Space`、`右 ⌥`、`右 ⌘` 或自定义）、切换智能/切换/按住模式、选择麦克风，以及开启轻柔提示音。

单次听写最长 2 分钟（最后 15 秒计时变暖色提示）。当前应用变化时，Kou 不粘贴；最近 30 条听写临时保存在菜单栏和“设置 > 最近”中（仅内存）。

在“设置 > 词汇”中输入术语回车即可添加，也可切换到纯文本批量编辑，更改会自动保存。

### 命令行

| 命令 | 作用 |
|---|---|
| `kou status` | 显示听写、快捷键、麦克风、模型和服务状态。 |
| `kou doctor` | 检查应用状态、麦克风、依赖、模型缓存和服务健康状态。 |
| `kou stats` | 显示本机听写次数与耗时分位数（仅数字，无文本）。 |
| `kou terms` | 编辑词汇表（支持 `kou terms list`、`add <词>…`、`remove <词>`）。 |
| `kou transcribe <文件>` | 转写音频文件。非 WAV 格式需 `brew install sox ffmpeg`。 |
| `kou restart` | 重启本机识别服务。 |
| `kou log` | 显示最近日志。 |
| `kou corpus on\|off` | 转写后保留或删除录音。默认关闭。 |
| `kou version` | 显示版本号。 |

Homebrew 安装会链接 `kou` 命令。手动安装时，使用 `/Applications/Kou.app/Contents/MacOS/Kou`。

## 隐私

- 快捷键不常驻 `CGEventTap`，不需要输入监控或辅助功能权限。
- 按下快捷键后，Kou 才保存音频。
- 每段录音转写后即删除。
- 最近听写仅存于内存，退出 Kou 后清空。
- 只有设置期间联网。

## 卸载

```bash
brew uninstall --zap --cask kou
```

手动安装时，删除 `Kou.app`，再运行：

```bash
rm -rf ~/Library/Application\ Support/Kou ~/Library/Caches/Kou
defaults delete io.github.sypsyp97.Kou
```

模型保留在 `~/.cache/huggingface`。没有其他应用使用时可删除。

## 从源码构建

需要 Xcode Command Line Tools 和一张代码签名证书。macOS 把麦克风和辅助功能权限绑定到签名，签名变化后要重新授权。

1. 创建证书：打开“钥匙串访问”，选择“证书助理 > 创建证书”，身份类型选“自签名根证书”，证书类型选“代码签名”。
2. 构建：
   ```bash
   git clone https://github.com/sypsyp97/kou.git && cd kou
   KOU_SIGN_IDENTITY="<证书名称>" bash build.sh
   ```
3. 把 `dist.noindex/Kou.app` 移到 `/Applications`。

## 开发

```bash
swift test
uv run --with-requirements Tests/runtime/requirements-dev.txt python -m pytest -q Tests
bash tla/check.sh            # TLA+ 协议模型，见 tla/README.md
bash Support/render-demo.sh  # 录制本文顶部的动画
bash release.sh <版本>        # 发布新版本并更新 cask
```

## 许可证

[MIT](LICENSE)
