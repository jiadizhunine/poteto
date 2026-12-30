<div align="center">

**English** | [简体中文](./README.md)

</div>

<h1 align="center">🥔 poteto</h1>

<p align="center"><img src="assets/icon.png" width="144" alt="poteto"></p>

<p align="center">Codex subscription usage and account management in your macOS menu bar</p>

poteto shows usage and reset times for official Codex subscriptions and lets you save and switch between official accounts. It requires macOS 14 or later. Menu switching uses the current user's `~/.codex/auth.json`. Adding accounts and starting the usage timer use the CLI bundled with the official ChatGPT app, in the system or user Applications folder or another location registered with macOS.

## Install

**v1.1.3** · [Download DMG](https://github.com/jiadizhunine/poteto/releases/download/v1.1.3/poteto-v1.1.3-macos-universal.dmg) · [Download ZIP](https://github.com/jiadizhunine/poteto/releases/download/v1.1.3/poteto-v1.1.3-macos-universal.zip) · [Release notes](https://github.com/jiadizhunine/poteto/releases/tag/v1.1.3)

Fixed a bug that could leave quota out of date and hide the subscription expiry date after your Mac woke from sleep.

Both packages support Apple Silicon and Intel. Open the DMG or extract the ZIP, drag `poteto.app` to `/Applications` or `~/Applications`, and open it. To upgrade, quit poteto and replace the app in its original location.

If macOS blocks the first launch, try opening the app, then go to **System Settings → Privacy & Security** and select **Open Anyway**. See [Apple's app-opening instructions](https://support.apple.com/en-us/102445).

Manage launch at login in settings. After moving the app, enable launch at login again to update its path.

## Use

1. Open poteto and click 🥔 in the menu bar.
2. Select **添加账号** (Add account) and sign in on the official login page.
3. View the plan, subscription date, usage, reset times, and any balance or reset credits returned by the service. poteto refreshes usage and the subscription date every 5 minutes. You can also refresh them manually.
4. Before switching accounts, quit ChatGPT and Codex normally, then select the target account.

<p align="center">
  <a href="assets/screenshot-menu-redacted.png"><img src="assets/screenshot-menu-redacted.png" width="340" alt="poteto menu panel"></a>
  <a href="assets/screenshot-redacted.png"><img src="assets/screenshot-redacted.png" width="224" alt="poteto usage details"></a>
</p>

After a scheduled or early reset, poteto sends a short message in a temporary session using the account's default model if all standard usage windows are full, the timer has yet to start, and the account can send. It retries once only if two consecutive refreshes still meet those conditions and the reset time keeps moving forward with each check. These messages use a small amount of quota. The two-message limit per account and cycle survives restarts, account switches, and manual refreshes.

ChatGPT desktop versions with a shared layout retain local projects and their chat assignments when you switch accounts. Cloud projects stay with their original account.

poteto restores missing `@` reference records for existing chats when ChatGPT quits or when you switch accounts in poteto. It supports desktop versions that use the v1 SQLite settings database and the JSON settings in `26.1111.21308` and `26.1111.71704`. This applies to unarchived local chats that previously supported native references. Open poteto, then quit and reopen ChatGPT. If `zstd` is installed, poteto can also read reference records from compressed logs.

For older ChatGPT versions with separate account layouts, poteto adds missing local projects and thread assignments while keeping the destination's organization. Before bringing projects to an account for the first time, sign in to it once in ChatGPT, then quit ChatGPT and Codex.

For an empty sidebar in an older account layout, use `--project-status` to inspect saved sources. Quit ChatGPT and Codex before running `--restore-projects`. For the newer shared layout, inspect projects directly in ChatGPT. [See the recovery steps](.agents/skills/poteto/references/project-recovery.md)

Account credentials are stored in the macOS Keychain. Account display information and usage records are saved locally.

OpenAI determines device limits for paid personal accounts on Go, Plus, and Pro. Around three accounts per device is a rough estimate. OpenAI has yet to publish a fixed cap. [OpenAI device limits](https://help.openai.com/en/articles/20001559-understanding-card-and-device-limits-in-chatgpt)

## Build from source

The macOS Swift compiler is required. `setup-signing.sh` creates a fixed local signing identity that later builds reuse.

```sh
git clone https://github.com/jiadizhunine/poteto.git
cd poteto
bash setup-signing.sh
bash build.sh
bash test.sh
bash install.sh
```

`install.sh` installs to `~/Applications/poteto.app` and enables launch at login.

To have an agent install, maintain, or troubleshoot the app, invoke `$poteto` in this checkout. [Project skill](.agents/skills/poteto/SKILL.md)

## License

[MIT](./LICENSE)
