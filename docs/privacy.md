# Privacy boundaries

| Data | Default destination | Retention |
| --- | --- | --- |
| Microphone buffers | Selected Apple or MLX recognizer in this process | Never written to disk; MLX has a ten-minute in-memory limit |
| Volatile partial transcript results | In-memory transcript assembler | Discarded after the turn |
| Final transcript | Deterministic Conservative cleanup or opt-in Apple on-device Polish cleanup | The finalized prompt is stored only when history is enabled |
| Last-turn text diagnostic | Settings, in memory only | Final raw and cleaned strings are overwritten by the next completed turn, cleared on request, and lost when Voice quits |
| Project vocabulary | Names and identifier fragments under the chosen directory | In memory; at most 100 terms; supplied to Apple Speech, Qwen, and Granite; not supplied to Cohere or Parakeet |
| MLX model weights | Pinned public Hugging Face snapshot selected in Settings | App-specific Application Support model store; excluded from backups; retained across launches; removable in Settings after switching to Apple Speech and the System spoken voice |
| Dictation backend preference | App `UserDefaults` domain | Stable backend identifier only; written after successful activation and retained across launches |
| Same-audio MLX comparison | Already cached local models, one at a time | Captured PCM, candidate transcripts, and metrics stay in memory; audio is discarded after completion or cancellation |
| On-device planning prompt and response | Apple `SystemLanguageModel` | Memory-only session |
| Codex or ACP planning prompt | Selected local agent process | Finalized text only; agent policy applies |
| Selected project during agent planning | Codex read-only sandbox or ACP working directory | The agent may read or transmit project context |
| ACP model, effort, mode, and other select choices | App `UserDefaults` domain | Successful string choices only, scoped to the selected ACP launcher; boolean session toggles are not retained |
| Spoken response | `AVSpeechSynthesizer`, or the opt-in local Qwen3-TTS model in this process | Not retained by Voice; MLX synthesis receives the response text only and produces audio in memory |
| Speech from `voice-say` while Voice is running | The `voice-say` process | Voice learns only that the program wants to speak, never the text or audio. `--play` works from a private temporary copy of the recording, deleted when it ends or is killed |
| Other programs' `say` commands during a dictation | Core Audio's process list, checked only while the microphone is open | Voice reads each process's ID, path, and owner to find `say`, and keeps nothing |
| Voice-clone reference clip | Local file chosen by the user, read by the local Qwen3-TTS Base model | Never uploaded; conditioned in memory per session; the file path and transcript persist in `UserDefaults` |
| Local history | App support file | Off by default; AES-GCM; bounded to 500 entries; disabling history does not delete existing data |
| History key | macOS Keychain | `WhenUnlockedThisDeviceOnly` |
| Agent notification preview, full text for Details/replay, tmux or Rex target, and optional Zed project path | Local signed Voice app over a private Unix socket, then macOS Notification Center | System-managed notification retention; repeated group replaces the prior notification; full text is bounded to 8 MiB. System-voice replay passes text to macOS `say` through a private temporary file that is unlinked before use. Below 100% volume or above normal speed, `say` renders each section's audio to a file in a private temporary folder; Voice deletes each file once it has played and the folder when replay ends, stops, or fails. |
| Optional phone notification | Explicitly configured ntfy HTTPS server | Provider configuration and retention policy apply; no request without `--push` or `--notify-push` |
| ntfy destination and access token | Voice's macOS Keychain | `WhenUnlockedThisDeviceOnly`; replaced by `configure-push`; not synchronized |
| Export | User-selected path | Explicit user action only |

Insertion remains bound to the exact captured element. With compatibility
insertion enabled, ChatGPT uses its native Paste command. Other apps try direct
Accessibility insertion first. When it is unsupported, Voice falls back to
PID-targeted Unicode events: automatically for cmux and Ghostty, and for other
apps through the compatibility setting, which is **on by default**. Rex,
Safari, and Brave instead use a temporary clipboard paste when that setting is
enabled, because they may interpret Unicode events as physical keys. Safari
and ChatGPT invoke their native Paste menu commands through Accessibility;
Voice does not use a global keyboard event or change Lockdown Mode. The
temporary text is marked local-only, transient, and concealed. Other local clipboard readers
may still see it. Voice preserves up to 64 MiB of existing clipboard data and
restores it only if no other process has changed the clipboard. macOS may ask
for permission to read the previous clipboard. Outside ChatGPT, apps that accept
direct insertion never reach either fallback. Fields identified by Accessibility as secure text
fields cannot use the clipboard route. Voice verifies the captured focus before
each grapheme event or paste and aborts without refocusing if it changed. Focus can
still change within the target process in the small interval between validation
and event delivery. Clipboard ownership is checked again after focus verification,
but these checks do not make shared-clipboard delivery atomic. Compatibility
text cannot submit a terminal command by including a line break.

The Diagnostics page keeps the latest prepared text and a bounded account of
the target app, insertion route, and result in memory. These are replaced by
the next turn or cleared by the user. Copying diagnostics is an explicit action;
the insertion account does not contain text read from the destination field.

Voice does not inspect shell startup files or unrelated credentials. The
notification CLIs read only their explicit `VOICE_NOTIFY_NTFY_*` overrides and
the `TMUX`/`TMUX_PANE` and `REX_SESSION`/`REX_BLOCK`/`REX_SERVER` context
needed for click handling. The MLX downloader uses
public Hugging Face infrastructure,
including storage and CDN endpoints, with no bearer token and an app-specific
Application Support model store that is excluded from backups. Qwen and Granite
tokenizers are parsed through an explicitly offline, cacheless client with a
fixed empty token, avoiding the dependency's environment-aware shared default.
MLX network access occurs only after a model is explicitly selected. Its requests
are limited to public model metadata and model files; the downloader sends no audio,
transcripts, vocabulary, or project files.
Downloaded weights live under
`~/Library/Application Support/io.blacktop.Voice/MLXModels`.

Agent notifications have a separate, explicit network boundary. The Mac path
authenticates the socket server's kernel audit token against the installed
Voice app's signing requirement before transmitting text or credentials. The
app also checks each client's kernel audit token against its Apple-anchored
signing-team requirement before reading a request. The service accepts only the
same local user, bounds request sizes and concurrent connections, and does not log
notification text or tokens. At click time it checks the recorded tmux server
process identity before selecting the pane. A Zed target stores a canonical local
directory and passes it to Zed's bundled CLI only when the notification is
clicked. Voice does not inspect project contents or store an arbitrary click
command. Opening a project is subject to Zed's own settings and privacy policy.
Native Rex targets retain full session/block IDs, a private local Unix socket,
the Rex server instance, and an optional exact Mac-client ID. Voice invokes only
fixed Rex control API methods through the installed CLI, with output and time
limits. It does not start a server, send terminal input, connect to a remote Rex
host, or store Rex credentials. Rex target metadata stays on the Mac.

With phone push enabled, the selected ntfy provider receives the title, body,
subtitle, topic, bearer token, and connection metadata. Its operators and server
retention settings are a separate trust boundary. Use an authenticated private
topic; an obscure topic name alone is not access control. Self-hosted ntfy may
use an upstream ntfy server and Apple's push infrastructure to wake the iOS app;
the [documented relay](https://docs.ntfy.sh/config/#ios-instant-notifications)
sends a poll request containing the message ID, and the phone then fetches the
message from the configured server. Voice sends no audio, full Details text,
tmux/Rex click target, or Zed project path through this path. HTTPS redirects are
rejected, and a server override cannot reuse a saved token for a different
destination.

The same-audio comparison mode does not widen that network boundary: it
uses only model snapshots already present in this store, runs one candidate at
a time, and never downloads missing models. Its captured PCM is not written to
disk and is discarded when comparison completes or is cancelled. Candidate
text and timing remain memory-only unless a later, separately documented export
action is added. The pinned Granite, Cohere, and Parakeet decoders cannot stop
mid-pass, so cancellation retains the PCM until the current pass returns and is
then unloaded; no later candidate is started.

Agent executables are launched directly with a minimal `HOME`, `TMPDIR`, and
standard macOS/Homebrew `PATH`; arbitrary parent-process variables and tokens are
not inherited. The Codex transport requests read-only,
no-approval planning and disables tool-command network access. Codex still uses
its configured model/account and can read project files inside the read-only
sandbox. A different ACP agent is also a separate trust boundary and must enforce
its own sandbox. If that agent requires authentication, Voice opens the terminal
login command the agent advertises in Terminal with the same minimal environment,
sends the selected method ID through ACP, and retries the failed request once.
Voice neither asks for nor stores the resulting credentials; their storage and
network behavior belong to the agent.

Private Apple framework handling is discovery-only. `VoiceExperimental` uses
explicitly opt-in filesystem-presence probes and makes no private calls. A probe
being loadable does not imply entitlement, stability, legality for distribution,
or permission to ship it. Public `SpeechAnalyzer`, `SystemLanguageModel`, and
`AVSpeechSynthesizer` remain the Apple product path; the optional MLX path uses
public open-source packages and model weights.
