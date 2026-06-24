# Codex Quota Menu Bar

A tiny macOS menu bar app that reads the latest Codex `token_count` event from local session logs and shows the remaining primary quota window in the status bar.

It defaults to starting at login. Click the `Codex ...%` menu bar item and toggle `Start at Login` to turn that on or off.

It does not use the network or any API key. It reads:

- `~/.codex/sessions/**/*.jsonl`
- `~/.codex/archived_sessions/*.jsonl`

## Requirements

- macOS 13 or newer
- Apple Silicon Mac
- Xcode command line tools with `swiftc`

## Build

```bash
./build.sh
```

The app bundle is written to:

```text
build/CodexQuotaMenuBar.app
```

## Run

```bash
./run.sh
```

The menu bar title shows the remaining 5-hour Codex quota, for example `Codex 77%`.

On first launch, the app writes a LaunchAgent pointing to the current `.app` path:

```text
~/Library/LaunchAgents/com.bowen.codex-quota-menubar.plist
```

## Check From Terminal

```bash
./build/CodexQuotaMenuBar.app/Contents/MacOS/CodexQuotaMenuBar --once
```

## Start At Login

```bash
./install_launch_agent.sh
```

This writes `~/Library/LaunchAgents/com.bowen.codex-quota-menubar.plist` and starts the app.

## Remove Login Item

```bash
./uninstall_launch_agent.sh
```

## Package

```bash
./package_release.sh
```

The distributable zip is written to:

```text
dist/CodexQuotaMenuBar-0.2.1-macOS.zip
```
