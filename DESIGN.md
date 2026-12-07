# Design

The direction behind Remora's own UI.

## Principles

- **System first.** Follow [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/) for macOS 27 and later. Remora looks as if Apple built it: stock controls, system colors, SF Symbols, and the system's own Liquid Glass. A deviation is taste, listed below with its reason.
- **Apple's words.** A command or setting that macOS already has keeps Apple's wording, such as Open in New Tab, Move Tab to New Window, Merge All Windows, and Finder's "Open folders in tabs instead of new windows".
- **The remote screen is the content.** Controls live in the toolbar and the menus. A note over a live remote screen is short and leaves by itself.
- **Tabs first.** A session opens as a tab in the main window. A tab can move to a window of its own, which shows only that session under its name. Closing that window closes the session.
- **The menu bar has every command.** Toolbar buttons, context menus and shortcuts repeat it.
- **One state, one signal.** A tab shows one icon. The state the person must act on wins.
- **A person outranks an agent.** While a command-line program controls a session, the window says so and Take Over is one click away.

## Taste

- **The tab strip is ours.** A window manager such as AeroSpace or yabai sees each system window tab as a window, and our tabs share one window until the person moves one out.
- **The menu bar icon turns screen sharing purple while an agent is in control.** No system color matches the system's screen capture indicator, and an agent that watches and drives a screen shares it. The agent's name shows for four seconds when it takes control, then only the purple stays until no agent is in control.
- **Glass holds plain fills.** A selected or hovered part inside a glass surface takes a plain fill, because glass on glass doubles the rims.
