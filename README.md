<div align="center">

[English](./README.en.md) | **简体中文**

</div>

<h1 align="center">🥔 poteto</h1>

<p align="center"><img src="assets/icon.png" width="144" alt="poteto"></p>

<p align="center">macOS 菜单栏里的 Codex 订阅额度与账号管理工具</p>

poteto 显示官方 Codex 订阅的额度与重置时间，支持保存多个官方账号并手动切换。需要 macOS 14 或更新版本。菜单切换使用当前用户的 `~/.codex/auth.json`。添加账号和启动额度计时使用官方 ChatGPT 应用内的 CLI，支持系统或用户的「应用程序」目录，以及系统已登记的安装位置。

## 安装

**v1.1.3** · [下载 DMG](https://github.com/jiadizhunine/poteto/releases/download/v1.1.3/poteto-v1.1.3-macos-universal.dmg) · [下载 ZIP](https://github.com/jiadizhunine/poteto/releases/download/v1.1.3/poteto-v1.1.3-macos-universal.zip) · [更新说明](https://github.com/jiadizhunine/poteto/releases/tag/v1.1.3)

修复了 Mac 唤醒后额度偶尔不刷新、订阅到期时间消失的问题。

两个安装包均支持 Apple Silicon 和 Intel。打开 DMG 或解压 ZIP，将 `poteto.app` 拖到 `/Applications` 或 `~/Applications`，然后打开。升级时先退出 poteto，在原位置替换应用。

首次打开若遇到 macOS 拦截，先尝试打开应用，再前往 **系统设置 → 隐私与安全性**，选择 **仍要打开**。详情见 [Apple 的打开应用说明](https://support.apple.com/en-us/102445)。

在设置中管理登录时启动。移动应用后，重新开启登录时启动以更新路径。

## 使用

1. 打开 poteto，点击菜单栏中的 🥔。
2. 选择 **添加账号**，在官方登录页面登录。
3. 查看套餐、订阅有效期、额度、重置时间和接口返回的余额或重置券信息。poteto 每 5 分钟刷新额度和订阅日期，也可以手动刷新。
4. 切换账号前，正常退出 ChatGPT 和 Codex，再选择目标账号。

<p align="center">
  <a href="assets/screenshot-menu-redacted.png"><img src="assets/screenshot-menu-redacted.png" width="340" alt="poteto 菜单面板"></a>
  <a href="assets/screenshot-redacted.png"><img src="assets/screenshot-redacted.png" width="224" alt="poteto 额度详情"></a>
</p>

自然重置或提前重置后，如果所有普通额度都已满、计时尚未启动，且账号可以发送，poteto 会用该账号的默认模型在临时会话中发送一条短消息。之后连续两次刷新都满足这些条件，且重置时间随查询时间往后推，才会补发一条。每个账号每轮最多两条，会消耗少量额度。切号、重启和手动刷新都不会清零次数。

采用共享布局的 ChatGPT 桌面版会在换号时保留本机项目和聊天归属。云端项目归所属账号管理。

poteto 会在 ChatGPT 退出后或通过 poteto 切号时，补齐旧聊天缺失的 `@` 引用记录。支持使用 v1 SQLite 设置库的桌面版，以及 `26.1111.21308` 和 `26.1111.71704` 的 JSON 设置。恢复范围是曾启用原生引用的未归档本机聊天。打开 poteto，然后完全退出并重新打开 ChatGPT 即可。系统已有 `zstd` 时，poteto 也能从压缩日志读取引用记录。

使用旧版 ChatGPT 的账号分区布局时，poteto 会自动补齐目标账号缺少的本地项目和聊天归属，并保留目标账号已有的整理。首次把项目带到一个账号时，先在 ChatGPT 登录该账号一次，然后完全退出 ChatGPT 和 Codex。

旧版账号分区布局中侧栏为空时，可以用 `--project-status` 查看已保存的来源。完全退出 ChatGPT 和 Codex 后运行 `--restore-projects`。新版共享布局直接在 ChatGPT 中检查项目。[查看恢复步骤](.agents/skills/poteto/references/project-recovery.md)

账号凭据保存在 macOS 钥匙串中，账号显示信息和额度记录保存在本机。

Go、Plus 和 Pro 等个人付费账号的设备限制由 OpenAI 判定。单台设备约 3 个账号是参考估计，OpenAI 尚未公布固定上限。[OpenAI 设备限制说明](https://help.openai.com/en/articles/20001559-understanding-card-and-device-limits-in-chatgpt)

## 从源码构建

需要 macOS 的 Swift 编译器。`setup-signing.sh` 创建本机固定签名身份，后续构建复用该身份。

```sh
git clone https://github.com/jiadizhunine/poteto.git
cd poteto
bash setup-signing.sh
bash build.sh
bash test.sh
bash install.sh
```

`install.sh` 安装到 `~/Applications/poteto.app` 并启用登录时启动。

想让 AI 帮你安装、维护或恢复项目，可以在仓库里调用 `$poteto`。[项目级 skill](.agents/skills/poteto/SKILL.md)

## 许可证

[MIT](./LICENSE)
