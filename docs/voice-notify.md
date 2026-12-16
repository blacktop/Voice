# voice-notify

`voice-notify` sends native Mac notifications through the signed Voice app. It
starts the app without taking focus when needed. The standalone CLI looks for
`/Applications/Voice.app` before asking Launch Services; a CLI embedded in an
app prefers its containing bundle. Both sides authenticate the connection, so
the app and CLI need Apple-issued signatures from the same developer.

Follow the [build and install guide](../README.md#build-and-install) to set up
the toolchain and signing. Then install everything and try a local notification:

```fish
just install
voice-notify --title "Build · Voice" --subtitle "Tests finished" \
    --message "All checks passed." --group voice-build --no-pane
voice-say --notify --notify-title "Build · Voice" \
    --notify-group voice-build "All checks passed."
```

To install only this CLI, run `just install-notify`; `just notify-cli` builds
it without installing. The signed executable goes under
`~/.local/libexec/voice-notify`, with an exec wrapper in `~/.local/bin`.
The app also includes `Voice.app/Contents/MacOS/voice-notify`.

If `configure-push` reports Keychain error `-34018`, the running app lacks a
valid Keychain entitlement or provisioning profile. Complete the
[signing setup](../README.md#build-and-install), run `just install-app`, and
retry configuration. The token stays in the device-bound Keychain; it is not
saved to the older login Keychain as a fallback.
If the build rejects a wildcard profile for missing Enhanced Security, enable
that capability on Voice's App ID and regenerate the provisioning profile.

For persistent alerts, open **System Settings → Notifications → Voice → Alert
Style → Persistent**. The first notification request asks for permission.
Sending the same `--group` again replaces that group's notification.

Voice stamps each notification with the time it was posted, so a stack of alerts
left overnight still shows when each one arrived. The subtitle starts with the
clock time, as in `3:14 AM · Tests finished`; callers do not pass it. A
replacement in the same `--group` carries its own time. The Details window
shows the weekday, date and time with the notification's age, such as
`Wed, Dec 2 at 3:14 AM · 6 hours ago`, and the age updates while the window is
open. Phone push is unchanged; the ntfy app shows its own delivery time.

Choose **Details…** from a notification's actions to open its complete text in
a resizable Voice window. Large messages have page controls; Copy and Speak
still use the complete text. macOS may place the action in the notification's
options menu. **Speak** runs macOS `say` without overriding your Read & Speak
voice or rate. The playback menu also offers **Speak with Selected Voice**,
which uses the engine chosen in Voice's Speech settings, and **Speak with Apple
Speech**, which uses Voice's system-voice selection through AVSpeechSynthesizer.
All three play at the **Volume** and **Speed** set in Voice's Speech settings.
Volume is relative to the Mac's output volume and leaves the system volume
alone; Speed changes the pace without changing pitch. Below 100% volume or
above normal speed, Speak has `say` render each section to a file in a private
temporary folder and plays it with `afplay` at that level and speed, because
some voices, Siri voices among them, ignore `say`'s own commands. The first
words take a moment longer to start, and each file is deleted once it has
played.
Replay feeds long messages to the chosen engine in short sections, so playback
can begin before the whole message is processed. Reading a very large message
can still take hours; Stop cancels the current section and the remaining text.
Neural voices may need time to generate audio; the window shows **Preparing
audio…** until playback starts. **Stop** or closing the window cancels playback.
If another `voice-say` is speaking, wait for it to finish and press Speak again.
When the notification has a destination, **Open in Rex**, **Open in Zed**, or **Go to Terminal**
follows the same target as clicking the notification itself. The window remains
available for reading or replaying the message.

The full text stays in the local notification metadata for as long as macOS
retains that notification. To keep a short banner and supply a separate full
message, pipe UTF-8 text to `voice-notify --details-stdin`:

```fish
cat report.txt | voice-notify --title "Build · Voice" --message "Report ready." \
    --group voice-report --no-pane --details-stdin
```

The input must finish within 60 seconds and fit in 8 MiB. Empty, malformed, or
oversized input fails without posting. Without this flag, Details shows the
normal message. Install the updated app and CLI together with `just install`;
an older app rejects requests carrying separate Details text.

`voice-say --notify` includes the complete text
prepared for speech, even when `--notify-message` overrides its short preview.
Details are limited to 8 MiB. If prepared speech exceeds that limit, speech
continues and the notification keeps only its short preview. Phone push
continues to contain only the normal notification body.

`--pane %3` records a tmux pane for the click action. The default comes from
`TMUX_PANE`; use `--no-pane` to omit the tmux target or `--tmux-socket PATH` to
choose a server. On a click, Voice finds the pane's current session and the
most recently active client already showing it. It selects that pane and
window, then raises the client's terminal app. If no client shows the session,
Voice only raises the latest client's terminal app. It never switches a client
to another session.

`voice-notify` exits 0 when every requested channel accepts the notification,
64 for invalid arguments, and 1 for delivery or configuration failure. A
successful exit means the request was accepted; it doesn't prove that someone
saw the alert.

## Native Rex sessions

Inside a local Rex terminal, Voice attaches the block named by `REX_BLOCK`.
Rex sets only `REX_BLOCK` and `REX_SERVER`, so Voice asks Rex for the session
that holds the block unless `REX_SESSION` or `--rex-session` supplies it. It
uses the block only when the command runs under that block's terminal process:
a daemon or tmux server started in a Rex block keeps the block's variables
after it stops running there, so its notifications get no Rex target. If Rex
cannot answer, the notification posts without a Rex target and the command
reports the Rex error. An existing tmux pane,
explicit tmux socket, or explicit Zed project keeps priority. Use `--no-pane`
when you want the native Rex destination even if the shell inherited tmux
context:

```fish
voice-notify --title "Build · Voice" --message "Ready for review." \
    --group voice-rex-build --no-pane
```

For an explicit target, use `--rex-session`, `--rex-block`, and optionally
`--rex-server`. Session and block values must be full Rex IDs, not labels or
suffixes. `--rex-server` accepts a local Unix socket path or `unix:///…` URL and
defaults to `REX_SERVER`, then the local Mac server socket. Remote server
addresses are not supported in this version.

```fish
voice-notify --title "Build · Voice" --message "Ready for review." \
    --group voice-rex-build --rex-session "$REX_SESSION" \
    --rex-block "$REX_BLOCK" --rex-server "$REX_SERVER"
```

Explicit Rex options cannot be combined with a tmux or Zed target. `--no-rex`
disables automatic Rex targeting; `--no-pane` continues to affect only tmux.
Install Voice and the CLI together: older apps reject Rex-aware requests.

At posting, Voice records the private socket, the Rex host ID, and the full
session and block IDs. At click time, it looks the block up by its ID, so a
click still works after Rex restarts or updates itself, or after the block's
tab moves to another session. Voice focuses the block and asks one connected
Rex Mac client to show it. If the block has closed, Rex shows the block's last
session instead and Voice reports that the block is gone. Voice refuses a
different Rex host or a server that restarts during the click.
Voice picks the Rex app at click time, because a Rex app gets a new client ID
each time it starts. It prefers an app already showing the block's session and
refuses to choose between two that match equally. The Rex app must be running
and connected; Voice does not start or reconfigure servers, create panes, or
send terminal input. Both the notification body and **Open in Rex** in Details
use this route.
Rex must also allow client actions: turn on **Remote Control** in its
**Settings → Rex Server** panel. If it is off, Voice reports Rex's refusal.

## Zed projects

Add `--zed-project PATH` to open or focus a local project when you click the
notification. The path must be an absolute, existing directory on a local
volume. Voice resolves symlinks and records the full path, so two projects
named `dotfiles` aren't treated as the same project.
Install the updated app and CLI together with `just install`; an older Voice
app rejects project-aware requests.

```fish
voice-notify --title "Build · dotfiles" --message "Ready for review." \
    --group dotfiles-build \
    --zed-project /Users/blacktop/Developer/Mine/blacktop/dotfiles --no-pane
```

To include the current tmux pane, omit `--no-pane`. A hook that already resolved
an exact target can pass `--pane %3 --tmux-socket /absolute/path/to/socket`
alongside `--zed-project`. Voice performs the usual tmux selection first, then
asks Zed to open the project. If Zed fails, Voice raises the tmux client's host
app. No phone notification is sent by these examples.

Voice uses the running Zed installation. When Zed is closed, it prefers
`/Applications/Zed.app`, then checks registered Stable, Preview, Nightly, and
Dev builds in that order. It invokes that app's bundled CLI with `--existing`.
In the
[audited Zed 1.22.0 implementation](https://github.com/zed-industries/zed/blob/v1.22.0/crates/zed/src/zed/open_listener.rs#L791),
this reuses a project by full path or opens it in the current window. Zed's
public CLI cannot enumerate project roots, choose a native window by ID, or
reveal an existing terminal tab by PID. Multiple project windows are supported;
if the exact same project is open more than once, Zed chooses which copy to
focus. Voice still refuses to choose between different running Zed installations.
On failure, it shows a local error notification and retains the tmux host-app
fallback. A hidden terminal tab may need to be selected manually.

## With voice-say

`voice-say --notify` posts a short preview once it acquires the speech lock.
Skipped speech posts nothing. Notification delivery runs alongside speech,
and the command waits for its result after releasing the lock. Use
`--notify-title`, `--notify-subtitle`, `--notify-message`, `--notify-group`,
`--notify-pane`, `--notify-no-pane`, `--notify-tmux-socket`, and
`--notify-zed-project` to override the notification fields. The corresponding
`--notify-rex-session`, `--notify-rex-block`, `--notify-rex-server`, and
`--notify-no-rex` options control native Rex targets.
A delivery failure
is printed without interrupting speech, then the command exits nonzero.

## Phone notifications

Phone push uses [ntfy](https://docs.ntfy.sh/), which you can self-host. Install
the [ntfy iOS app](https://docs.ntfy.sh/subscribe/phone/), create a private topic
with authenticated read/write access, and subscribe to it. Then save the
server, topic, and access token in Voice:

```fish
voice-notify configure-push --server https://ntfy.example.com \
    --topic private-agent-alerts
voice-notify --title "Build · Voice" --message "Ready for review." \
    --group voice-build --no-pane --push
```

`configure-push` asks for the token without echoing it. For automation, pass
`--token-stdin` and pipe one token line. Voice stores the destination and token
together in its device-bound Keychain. You can override them with
`VOICE_NOTIFY_NTFY_SERVER`, `VOICE_NOTIFY_NTFY_TOPIC`, and
`VOICE_NOTIFY_NTFY_TOKEN`. Changing the server requires an explicit token.

Phone delivery only happens with `--push` or `voice-say --notify --notify-push`.
The title is unchanged, and the subtitle goes above the message. If push
fails, an accepted Mac notification stays in place. The ntfy provider controls
its own retention, and self-hosted iOS setups may use an
[upstream relay and Apple's push service](https://docs.ntfy.sh/config/#ios-instant-notifications).
Read the [privacy details](privacy.md) before enabling it.
