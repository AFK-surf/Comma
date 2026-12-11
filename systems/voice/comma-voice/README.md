# comma-voice

Reference client and Twilio-free E2E driver for the `comma.voice.v1` WebSocket voice API ([contract](../../../docs/messaging-voice.md#websocket-voice-api)).

## Configuration

| Setting | Flag | Environment variable |
| --- | --- | --- |
| Salix base URL (`http`, `https`, `ws`, or `wss`) | `--server` | `COMMA_VOICE_SERVER` |
| Agent Group id | `--group` | `COMMA_VOICE_GROUP` |
| Voice agent API key (`salix_vk_...`) | `--key-file PATH` | `COMMA_VOICE_API_KEY` |

The key has no flag value (keeps it out of process lists); it travels only in `Authorization`, never the URL.

## Commands

```sh
comma-voice check                      # readiness, formats, limits; non-zero on auth failure or "ready": false
comma-voice devices
comma-voice call [--format pcm16_24k|pcmu_8k] [--display-name NAME] [--json] [--echo-gate] [--capture-device N] [--playback-device N]
comma-voice call --input in.wav --output out.wav --tail 15s
arecord -f S16_LE -r 24000 -c 1 -t raw | comma-voice call --input - --output - | aplay -f S16_LE -r 24000 -c 1
```

miniaudio has no echo cancellation: use headphones or `--echo-gate` (which also prevents interrupting the agent). Ctrl-C sends `session.end` and waits 2 s; a second Ctrl-C exits. File mode takes mono 16-bit PCM WAV at 8 or 24 kHz (`--input -` raw, `--input-rate`), sends 20 ms frames in real time, then silence until `--tail` (default 10 s) passes without agent audio; `--output -` cannot combine with `--json`. Marks are answered with `output.played` as playback passes them; `output.clear` drops queued audio and answers its marks.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Normal end: `session.ended` or close 1000 |
| 2 | Usage error, a bad input file, or no device support in this build |
| 3 | Authentication: HTTP 401 or 403, or close 4401 |
| 4 | Group busy: close 4409 or HTTP 409 |
| 5 | Any other close code, connection error, or readiness failure |

## Build and test

```sh
go build -o comma-voice .                                  # needs cgo; loads ALSA/PulseAudio/JACK at run time
CGO_ENABLED=0 go build -tags nodevice -o comma-voice .     # check and file mode only (devices exit 2)
go test ./... && CGO_ENABLED=0 go test -tags nodevice ./...
```

Version: `-ldflags "-X main.version=..."`.

## Licenses

| Dependency | License |
| --- | --- |
| `github.com/gorilla/websocket` v1.5.3 | BSD-2-Clause |
| `github.com/gen2brain/malgo` v0.11.26 | Unlicense (public domain) |
| miniaudio 0.11.25, bundled in malgo | Public domain (Unlicense) or MIT No Attribution, at your choice |

The `nodevice` build contains neither malgo nor miniaudio.
