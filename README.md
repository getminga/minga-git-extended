# GitExtended

GitExtended adds a Git status sidebar, staging and commits, branch and stash management, diff views, and conflict resolution to Minga. Minga's built-in Git indicators work without it.

## Install

Add this to your Minga `config.exs` and restart. If you installed GitExtended from Git, replace your existing declaration rather than adding a second one.

```elixir
extension :minga_git_extended, hex: "minga_git_extended", version: "~> 0.1.2"
```

Open a file in a Git repository and press `SPC g g` to open Git Status. When the sidebar has focus, `r` refreshes it and `q` closes it. In the terminal, use `j` and `k` to select a row and `p` to preview its diff. On macOS, right-click a file in the sidebar and choose **Open Diff**. Press `SPC g s` (**Stage hunk**) to stage only the change under the cursor.

In Vim Normal mode, use `]d` and `[d` to jump between Git hunks in a file or a GitExtended diff. `]c` and `[c` do the same thing. Use `]x` and `[x` to jump between merge conflicts.

To open a diff from the keyboard, use `SPC g d` in the terminal or `SPC g d f` in a native GUI. In a native GUI diff, use `SPC g d s` to switch between unified and side-by-side layouts.

Use GitExtended 0.1.2 or later with the Minga build that moves these keybindings out of core. Earlier Minga builds supply these shortcuts themselves.

`SPC g f` opens the changed-file picker, `SPC g l` opens the log, `SPC g b` switches branch, and `SPC g B` shows blame for the current line. These keys follow Minga's [key design](https://github.com/getminga/minga/blob/main/docs/design/keys.md). Staging the whole file has no leader key; run the **Stage current file** command from the command palette. Remove the configuration line and restart to disable GitExtended.

## Develop

Use the Elixir and OTP versions in `.tool-versions`. To check the extension against the published Minga SDK 0.2.2 without loading the editor:

```sh
mix deps.get
mix compile --warnings-as-errors
```

For integration tests, use a compatible Minga source checkout. The tests start an isolated host and do not use your normal Minga configuration.

```sh
MINGA_HOST_SOURCE=/path/to/minga MIX_ENV=test mix deps.get
MINGA_HOST_SOURCE=/path/to/minga mix test
```

Set `MINGA_SDK_PATH` to a local SDK checkout when validating against an unpublished SDK candidate.

To verify `q` and `r` through real extension admission, run the following from a Minga source checkout. Run it once with a host that reports SDK 0.2.2 and once with a host that reports SDK 0.3.0 and supports focused sidebar shortcuts. The 0.2.2 host must use the existing raw keys; the 0.3.0 host must use the declared actions. Verify both hosts and build the package against the published SDK before releasing.

```sh
MIX_ENV=test mix deps.get
MIX_ENV=test mix native.build.support
mix test /absolute/path/to/minga-git-extended/integration/focused_status_shortcuts_test.exs
```
