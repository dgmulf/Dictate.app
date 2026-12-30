# Dictate

A macOS 14+ menu bar app for dictation with ElevenLabs Scribe v3 Live.

<img src="docs/settings.png" alt="Dictate Settings showing microphone, shortcut, dictation, and window context options" width="470">

## Installation

The [v0.2.0 preview](https://github.com/dgmulf/Dictate.app/releases/tag/v0.2.0) is for Apple silicon. It’s signed for development, not notarized, so Gatekeeper may block it. See [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445) or build from source.

To build locally, install Xcode’s command line tools and run `bash build.sh`. The script creates `Dictate.app` in the project root. Copy it to Applications and open it there, or run the bundle in place. Don’t run the bare SwiftPM executable.

The script automatically selects a signing identity only if it finds exactly one valid Apple Development identity. If you have several, run `security find-identity -v -p codesigning` and use `SIGN_IDENTITY="<fingerprint>" bash build.sh` to choose one. If you have none, create one in Xcode. The script doesn’t fall back to ad hoc signing. Switching identities can require granting permissions again.

## First Run

Paste just the ElevenLabs API key in Settings and click Save. Dictate stores it in your Mac’s Keychain. You can replace or remove it from Settings. Only the opt-in live tests use the project’s `.env` or `ELEVENLABS_API_KEY` environment variable.

Allow Microphone and Accessibility. Allow Screen Recording for OCR, then quit and reopen if requested. Select the input device and shortcut in Settings. If Option-Space is already assigned to another app, release it there or select another combination.

“Lowpass filter” is on by default on macOS 14.2 and later. Allow System Audio Recording to filter playback locally during dictation. “Remove filler words and false starts” is also on by default. You can turn either setting off in Settings.

Close Settings, focus an editable field, and press Option-Space. The menu bar timer indicates an active session. By default, Dictate waits until you stop to paste once. Enable “Paste each turn automatically” in Settings to restore automatic turn prediction. Escape stops the session and discards unpasted speech without undoing earlier pastes. Press Option-Space again to stop the microphone and send the last buffered audio with a manual commit. Keep the target focused until the timer disappears. Secure fields and apps that block synthetic paste may not work.

## Keyterm Monitor

Choose Keyterm Monitor from the menu bar to see proposed and accepted words. The floating panel shows the last session until another starts. In paste-on-stop mode Dictate buffers up to 1.2 seconds of microphone audio locally while gathering terms. ElevenLabs may still split long recordings at about 36 seconds. Dictate joins those segments before pasting, but cannot guarantee punctuation across the split.

## Context and Cost

In Settings → Keyterm dictionary, enter one word or phrase per line. Entries are saved locally and sent to ElevenLabs every session, even with window context off. Dictate reserves space for them first, then appends them to each window keyterm list. Your spelling wins over case-insensitive matches. The dictionary accepts up to 36 characters per entry and shares a limit of 50 terms and 1,000 UTF-8 bytes with window context. Clear the dictionary to stop sending personal terms.

With window context enabled, Dictate sends ElevenLabs up to 50 characters immediately before the cursor or selection as `previous_text` on the first audio chunk. This text is sent verbatim, without keyterm filtering. Dictate skips it for secure fields or when Accessibility cannot read the range.

Enable “Include selected text in other apps” under Window context to also extract keyterms from selections when dictation starts. This is off by default. Dictate checks each other regular app’s last focused control via Accessibility, including in hidden apps. Apps that don’t expose a selection or respond too slowly may be skipped. OCR stays limited to the starting window. Extracted terms from selections also go to ElevenLabs.

Dictate streams audio while it extracts terms from the starting window using Accessibility and Vision. It sends cumulative replacements via `update_keyterms`. [ElevenLabs keyterm updates](https://elevenlabs.io/docs/eleven-api/guides/how-to/speech-to-text/batch/keyterm-prompting) do not retroactively change audio already awaiting a commit. Terms that arrive late may only help subsequent turns.

Audio and selected words or short names go to ElevenLabs. The app does not save recordings, transcripts, or screenshots. Term filtering is best effort, not guaranteed redaction. Disable window context before dictating over sensitive content. Audio streaming uses credits, including pauses, and keyterms cost extra. Stop when finished.

## Tests

Run `swift test --disable-sandbox` for offline tests. To explicitly use credits on two short synthetic utterances, run `DICTATE_LIVE_TEST=1 swift test --disable-sandbox --filter ScribeTests.testLive`. Neither test suite records a microphone, captures a real window, or pastes into another app.
