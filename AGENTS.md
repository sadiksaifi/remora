# Remora

A native macOS desktop client for RDP and VNC.

## Architecture

- Put behavior, invariants, and cleanup in deep modules with narrow interfaces. Expose intentional operations and typed recoverable failures.
- Keep product policy portable. Reach frameworks, external systems, and capabilities through narrow adapters chosen by constructor injection. Add a boundary only for durable replaceability or locality.
- Less code is better code: every line we own is maintenance. Prefer an Apple framework, FreeRDP, LibVNCClient, or a well-maintained library over writing our own, and cut features and flags that another path already covers.

## Design

- Read `DESIGN.md` before changing a window, a control, a menu, or user-facing text.

## Development

- Run tasks with `mise run`. Before a commit, run only the checks for what changed, such as `mise run test --filter <name>`. Before pushing or opening a PR, run `mise run check`.
- Verify changes in Remora Dev, which `mise run launch` builds and opens, and leave the installed Remora untouched.

## Agent interface

- Agents learn the `remora` CLI from `remora help` and from `error.suggestion`. When a change alters what the CLI does, update the command's page in `RemoraCLI/Help.swift` and the failure's suggestion in `ControlFailure.suggestions` in the same change. The build fails on a command without a description, on a help page that leaves out or invents an argument or option, and on a `remora ...` command in a help page, a suggestion or the skill that no longer parses.
- Every command prints one JSON envelope with a `version`. Bump `Envelope.version` when an existing parser needs a new branch. Added optional fields, commands and flags do not bump it.
- `skills/remora/SKILL.md` holds only the policy that help cannot state.
