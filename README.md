<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon-dark.png">
    <img src="assets/icon.png" width="128" height="128" alt="">
  </picture>
</p>

<h1 align="center">Remora</h1>

<p align="center">Remora is a fast, native remote desktop client for macOS with RDP and VNC support. Connect to Windows, Mac, and Linux machines, and let AI agents like Claude Code, Codex, and OpenCode control them.</p>

<p align="center">
  <a href="https://github.com/sadiksaifi/remora/releases/latest"><img alt="Download for macOS" src="https://img.shields.io/badge/Download-macOS-10B981?style=for-the-badge&labelColor=1F2937&logo=apple&logoColor=white"></a>
</p>

<p align="center">
  <img src="assets/demo.gif" width="100%" alt="Remora switching between macOS, Debian and Windows sessions in one window">
</p>

## Highlights

- **Protocols**: Remora supports RDP and VNC (including Apple Screen Sharing), so you can connect to Mac, Linux and Windows machines.
- **Rendering**: Metal and hardware video decoding keep the remote desktop sharp and responsive.
- **Computer use**: Your AI agents, such as Claude Code and Codex, can drive your remote machines.
- **Screen capture**: Take a screenshot or record a video of any remote desktop.
- **Shared clipboard**: Copy on one machine and paste on the other.

## Install

Download the DMG from the [latest release](https://github.com/sadiksaifi/remora/releases/latest), open it, and drag Remora to Applications.

> Remora supports only Apple silicon Macs with macOS 26 or later.

## AI agents

Your AI agents can see, click and type on your remote desktops through the `remora` command-line tool. To set it up, open Settings > Command Line in Remora:

- **Command-line tool**: Install puts `remora` in `~/.local/bin`, and offers PATH setup if your shell does not find it.
- **Agent skill**: Install links the skill into `~/.claude/skills` for Claude Code, and into `~/.agents/skills` for Codex, OpenCode, Cursor and other agents.

Then ask your agent to do something on one of your remote machines.

## Dotfiles

Remora saves preferences in `~/.config/remora/settings.json` and connection profiles in `~/.config/remora/connections.json`. If you set an absolute `XDG_CONFIG_HOME` in the app's launch environment, Remora uses the `remora` directory there. You can edit the files or symlink them into your dotfiles repository. The `$schema` URL in each generated file gives your editor completions for that Remora release. Remora validates both files offline with the schemas bundled in the app.

Remora imports existing profiles and preferences on first launch. Each profile's UUID keeps its saved password linked in Keychain. Connection history stays on the Mac.

## License

Remora is open source under the [GNU GPL v3](LICENSE).
