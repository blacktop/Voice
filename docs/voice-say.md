# voice-say

`voice-say` brings Voice's local voices to scripts and agents.
Follow the [build and install guide](../README.md#build-and-install) to set up
the toolchain and signing, then try it:

```fish
just install-cli    # builds and installs voice-say to ~/.local/bin, no sudo
voice-say "Build finished."
voice-say --tier large --style "calm and unhurried" "Deploy is green."
voice-say --describe "a warm narrator with a South African accent" "Ready."
echo "piped text" | voice-say --voice Aiden
voice-say --file notes.txt
voice-say --file notes.md --timings
voice-say --file notes.md --announce-pause
```

By default, it uses the app's saved MLX voice settings, so it can reuse a
checkpoint you've already downloaded. Breeze is opt-in because it takes longer
to start speaking. If the app uses Breeze, the CLI falls back to Qwen3's small
preset checkpoint and the stored preset speaker. Pass `--engine breeze` with
`--describe` or `--clone` to select Breeze explicitly.

Each flag overrides only the setting it names. `--help` lists every option,
`--list-voices` shows presets and download sizes, and
`--generate-completion-script fish` emits shell completions.

Only one `voice-say` speaks at a time. If another invocation is already speaking,
the new one skips its work and exits 0. Pass `--wait` when the announcement
should wait its turn.

`--engine system` speaks with a voice built into macOS and loads no model. It
uses the voice from System Settings, or the one named with `--voice`; list them
with `say -v '?'`. `--play clip.wav` plays a finished recording instead of
speaking text, so other tools can take turns through `voice-say` too. `--play -`
reads the recording from standard input.

## Taking turns with Voice

While Voice is running, `voice-say` asks it for a turn. Voice plays one message
at a time, in the order they were asked for, whether they come from `voice-say`,
the **Speak** button of a notification, or Voice's own spoken answers.

Nothing plays while you dictate. Holding the dictation key stops the current
message at once. When you release it, that message starts again from the
beginning, before any others that are waiting. After more than two minutes of a
document, it continues from the paragraph it was reading instead. Narration you
paused with Space stays paused, and Space does not resume it until the dictation
is over. A new message waits for the dictation to end even without `--wait`.

To cut a message short, choose **Stop Speaking** in Voice's menu. It ends the
message for good, and the next one starts. A stopped `voice-say` exits 0: this is
not an error, and the text should not be spoken again another way.

`voice-say` does not start Voice for this. Without the app it speaks right away,
and separate invocations still take turns with each other.

A `say` command that another program runs directly cannot take a turn. Voice
pauses it during a dictation and lets it continue where it stopped, but **Stop
Speaking** does not end it. Audio from other players, such as `afplay` or a
browser, is not affected.

Use `just install-cli` instead of copying the executable by itself. MLX needs
the Metal resource bundles beside the real binary; the installer keeps them
together and puts an exec wrapper on PATH. The app also includes a copy at
`Voice.app/Contents/MacOS/voice-say`.

## Reading documents

Text arguments are spoken as plain text, with audio playing while the rest is
synthesized. Files and stdin go through Markdown narration. `--file` (`-f`) accepts
UTF-8 text and Markdown, up to 4 MiB; PDF and Word extraction isn't supported.
The path must name a regular file. Use `--file -` for piped input, and don't
combine a file with text arguments.

The narrator reads prose. Headings, blockquotes, paragraphs made entirely of a
quotation, and labels such as "Swift code" or "Table" use the checkpoint's other
preset speaker. Ryan's counterpart is Aiden, and vice versa. Described and
cloned voices keep the same speaker and change the delivery for each role.

Heading markers, setext underlines, and thematic breaks are omitted. List
markers are stripped, with a sentence boundary between items. A closed YAML
front-matter block is skipped at the start of a document. Other substitutions
keep dense agent output listenable:

- Fenced code becomes a short label such as "C code" or "Code block".
  Indented text, including error output and list continuations, stays speakable.
- Markdown and HTML tables become "Table".
- Hexadecimal addresses with at least eight digits after `0x` become "code
  address".
- Short URLs speak the host, such as "google dot com". A URL longer than
  48 characters, or one with a query or fragment, becomes "google URL".
  Subdomains and compound suffixes are preserved; paths and queries aren't
  spoken. Markdown links and images keep their readable labels.

These rules also apply with `--stream`. If no speakable text or omission cue
remains, the command exits before loading a model.

In interactive `--file` mode, press **Space** to pause or resume; Enter isn't
needed. The terminal displays "Paused" or "Resumed". Add `--announce-pause`
for spoken feedback from the system voice. While paused, synthesis can fill
the bounded playback queue and then waits. Ctrl-C stops narration, and the
terminal is restored on exit or job suspension. Keyboard controls use the
controlling terminal separately from stdin, so they also work with `--file -`.
Background jobs don't capture keys. Use `--no-controls` to disable them.

## Playback and tuning

Document narration prepares one paragraph while earlier audio plays. A
paragraph under about 500 characters stays in one synthesis call, which helps
keep the voice consistent. Longer paragraphs split between sentences; a single
sentence over 600 characters may split at a clause. For Qwen3 preset and
described voices, mlx-audio-swift prefills the complete text before generation
to avoid the pacing drift of Qwen's streaming prompt layout.

One loaded model produces audio in order. The player holds at most four
segments, plus one being prepared. Each segment is capped at 90 seconds of
decoded audio in both buffered and streaming modes. An overlong segment is
cancelled, reported on stderr, and skipped. Empty segments are also reported
and skipped. The command fails if the entire input produces no audio; these
diagnostics remain visible with `--quiet`.

Buffered playback trims quiet edges conservatively, leaving about 220 ms
between sentence groups and a full second between paragraphs. It preserves
breaths and pauses inside a group. The first group must finish synthesizing
before playback starts. `--stream` starts once about three seconds of audio are
ready and skips that pause normalization.

Qwen3-TTS speaks more quietly as a segment goes on and starts the next one loud
again. Voice evens this out before playback: it takes the loudness of the first
few seconds and changes later audio by at most 4 dB to match. Narrator,
heading, aside, and quote voices each keep their own loudness.

The default temperature is 0.6, below the model's 0.9, to reduce changes in
pitch and energy between utterances. `--temperature` adjusts the tradeoff with
expressiveness; 0 selects greedy sampling. `--seed` resets the sampler for
each utterance so a document can be read the same way again; Breeze ignores it.
Top-k is 50.
Described voices can choose a slightly different speaker on each call, so a
preset or clone is steadier for long reads.

`--speed` uses pitch-preserving time stretching during playback. For example,
`--speed 1.2` reads 20% faster and shortens pauses by the same factor. It works
with every model without relying on the model to follow pace instructions.

`--volume` scales playback amplitude linearly. For example, `--volume 0.5`
halves the amplitude. Use a number greater than 0 and at most 1 (default
`1.0`). It applies to arguments, files, stdin, `--stream`, and the optional
spoken pause cue. It does not change the Mac's system volume. Unlike the voice
and engine, the Volume and Speed settings in Voice's Settings are not
inherited; pass `--volume` and `--speed` instead.

This option first appears in `voice-say` 0.1.1. Scripts can check whether
`voice-say --help` lists `--volume` before passing it.

Use `--timings` to report model preparation, synthesis and audio durations,
trimmed silence, the longest internal quiet interval, queue wait, and playback
idle time. Output goes to stderr even with `--quiet`. Compare the same text
with `--stream --timings` to distinguish silence in the generated audio from
gaps while the player waits for more. Streaming synthesis times exclude queue
waits and are approximate because decoding can continue during those waits.
Buffering can't hide sustained synthesis that's slower than playback.

## Notifications

Add `--notify` to post a Mac notification alongside speech:

```fish
voice-say --notify --notify-title "Build · Voice" \
    --notify-group voice-build "All checks passed."
```

The banner has a short preview. Its **Details…** action opens the complete
text prepared for speech, with a **Speak** button that starts quickly using the
macOS voice. Choose **Speak with Selected Voice** from its playback menu to use
Voice's configured engine. This also works when `--notify-message` supplies a
custom preview. If the prepared text exceeds the 8 MiB Details limit, speech
continues and the notification keeps only its short preview.

Use `--notify-zed-project /absolute/project/path` to attach a Zed project.
Native Rex sessions are detected automatically when no tmux or Zed target takes
priority. See [Rex notification targeting](voice-notify.md#native-rex-sessions)
for the `--notify-rex-*` overrides and local-server limits.
The [notification guide](voice-notify.md#zed-projects) explains window-selection
limits, metadata overrides, speech-lock behavior, and optional phone push.
