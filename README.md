# Desert Bus Guitar Auto Player

[![Reviewed on ScriptBlox](https://scriptblox.com/badge/Desert-Bus-Guitar-Auto-Player-245149)](https://scriptblox.com/script/Desert-Bus-Guitar-Auto-Player-245149)

MIDI-to-Advanced-Guitar auto player for **Desert Bus** (Roblox), with a Fluent GUI, dynamic **Auto BPM** detection per section, smart melody + bass + harmony voicing, and real OS keyboard input so the game actually plays and replicates notes.

> **Important:** Desert Bus only plays guitar notes from real `InputBegan` keyboard events (which then fire the guitar's `RemoteEvent` to the server). The Roblox window **must stay focused** while playing — playback pauses automatically when you alt-tab.

## Quick Run

Drop any `.mid` / `.midi` file into your executor's workspace folder:

```text
<executor>/workspace/desertguitarplayer/yourmidihere.mid
```

Then execute:

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/JustAMaleScripts/desert-bus-guitar-auto-player-script/main/desertguitarplayer.lua"))()
```

Or run `desertguitarplayer.lua` directly from this repo.

## Features

- **Fluent GUI** with MIDI file picker, Refresh button, live Song Info & Status readouts, Play/Resume, Pause, Stop, and Loop toggle (counts loops).
- **Auto BPM (detect `.mid`)** — scans the loaded MIDI's onset gaps and automatically slows down only sections faster than `TARGET_GAP_MS` (`20 ms` ≈ 50 onsets/sec, safe at 60 FPS), then speeds right back up to `1.00x` on easy parts (so fast intros like Rush E keep their feel).
- **Target BPM → Speed converter** — type a target BPM to calculate `Speed = target / base BPM`, or click **Apply safe constant BPM** for one steady tempo.
- **Smart chord voicing & bass preservation** — folds notes below the guitar's range (`41` / `F2`) up an octave by default instead of dropping them (so bass beats don't vanish into silent holes), folds notes above `84` (`C6`) down, and picks melody + bass + distinct pitch-class harmony while avoiding double-hitting string 0 (`80–84`).
- **Rush E detector** — reports note count, duration, BPM range, peak notes/sec, and whether the file matches Rush E (by name or heuristic).
- **Explicit column sync & singleton guard** — tracks the active fret column (`S.curColVK`) across pause/resume/loop, and tears down any previous running copy via `CoreGui.__DGP_KILL` so two instances never fight over keys.
- **Optional Auto-adjust (key verification)** — watches `InputBegan` to confirm the game actually received the keys you sent.
- **Cross-executor compat shim** — falls back from `keyclick()` to `keypress()`/`keyrelease()`, checks `isrbxactive`/`iswindowactive`/`isgameactive`, guards `mousemoveabs`/`mouse1click`, and warns if `readfile()` truncates null bytes.

## Hotkeys

| Key | Action |
|---|---|
| `F6` | Play / Pause (auto-equips Guitar & tries to click `ADVANCED`) |
| `F7` | Stop & reset to start |
| `F8` | Reload current `.mid` |
| `RightCtrl` | Hide / show the GUI window |

## Optional: `guitarfit.py` (bake tempo map into the `.mid`)

If you want the `.mid` file itself to carry the tempo map (`0xFF 0x51` events) and adaptive chord voicing before loading it in Roblox:

```bash
python guitarfit.py "song.mid"
```

Outputs `song_guitar.mid` (automatically detected by `desertguitarplayer.lua`, which skips Lua-side thinning for `*_guitar.mid` files and plays them cleanly at `1.00x`).

Useful flags:
- `--min-dt 20` — minimum ms between consecutive onsets before tempo slows down (default `20 ms`)
- `--chord 4` — max notes kept on slow passages (adaptive: `4` slow, `3` medium, `2` fast)
- `--min-speed 0.40` — slowest allowed fraction of original tempo
- `--drop-low` — discard notes below `41` (`F2`) instead of folding up an octave
- `--no-tempo` — keep the original tempo map untouched

## How Desert Bus Advanced Guitar Works

Verified directly from the game's `Guitar` client scripts:
- **20 column (fret) keys:** `E R T Y U P - = [ ] F G H J K L ; ' M ,`
- **6 string keys:** `N B V C X Z` (open MIDI notes `65, 60, 56, 51, 46, 41`)
- **Formula:** `note = open + col - 1` (playable range: **`41..84`**, i.e., `F2..C6`)
- Note numbers match standard MIDI pitches.

## Optional `config.json`

Create `<executor>/workspace/desertguitarplayer/config.json`:

```json
{
  "FILE": "yourmidihere.mid",
  "SPEED": 1.0,
  "TRANSPOSE": 0,
  "LEAD_IN": 1.0,
  "AUTO_BPM": true,
  "AUTO_EQUIP": true,
  "AUTO_ADVANCED": true
}
```

## Executor Compatibility

### Required APIs
- **Filesystem:** `isfile`, `isfolder`, `makefolder`, `listfiles`, **binary-safe `readfile`** (`.mid` files contain `\0` bytes)
- **OS Input:** `keyclick(vk)` *or* `keypress(vk)` + `keyrelease(vk)`, `isrbxactive()` (optional fallback included), `mousemoveabs()` + `mouse1click()` (only for auto-clicking `ADVANCED`)
- **UI/Loading:** `game:HttpGet`, `loadstring`, `CoreGui` access (for Fluent UI)
- *Does not use* `hookfunction`, `getconnections`, `Drawing`, `firesignal`, `getgc`, or `getgenv`.

### Status by Executor

| Executor | Status | Notes |
|---|---|---|
| **Real** | Verified working | Tested live in Desert Bus (input, binary `readfile`, Fluent UI). |
| **Isaeva** | Likely working | High-sUNC Windows executor; not directly tested. |
| **Volcano** | Likely working | High-sUNC Windows executor; not directly tested. |
| **Athena** | Likely working | High-sUNC Windows executor; not directly tested. |
| **Velocity** | Likely working | High-sUNC Windows executor; not directly tested. |
| **Synapse Z** | Likely working | Full Windows executor; not directly tested. |
| **SirHurt** | Untested / partial | Verify binary `readfile` and OS input functions. |
| **Solara** | Likely fails | Lower sUNC; OS input & binary `readfile` are common gaps. |
| **Xeno** | Likely fails | Lower sUNC; OS input & binary `readfile` are common gaps. |
| **Mobile executors** (Delta, Codex, Arceus X, etc.) | Not supported | No Windows OS virtual-key API. |
| **Mac executors** | Unlikely | Uses Windows virtual-key codes (`0x45`, `0xBD`, etc.). |

### 10-second executor self-test

```lua
for _, n in ipairs({"isfile","isfolder","makefolder","listfiles","readfile","keyclick","keypress","keyrelease","isrbxactive","mousemoveabs","mouse1click"}) do
    print(n, typeof(rawget(getfenv(), n) or (getgenv and getgenv()[n])))
end
writefile("__dgp_bin_test", "MThd\0\0\0\6")
print("binary readfile:", #readfile("__dgp_bin_test") == 8)
```

If `binary readfile: true` and either `keyclick` or `keypress` + `keyrelease` prints `function`, it should run.

## Known Limits

- Roblox must stay focused on Windows — unfocused windows don't receive OS key presses.
- Games process input once per render frame (~60 FPS = 16.67 ms). Extreme Black-MIDI files need **Auto BPM** or `guitarfit.py`.
- Acoustic guitar samples ring out naturally with no note-off cutoff, so very dense chords can sound washed out.
- The lowest note in Desert Bus Advanced Guitar is `F2` (MIDI `41`). For songs in A minor / E minor that hit `E2` (MIDI `40`), set **Transpose** to `+1` if you want the bassline to stay strictly descending instead of folding `E2` up to `E3`.

## License

MIT — see [LICENSE](LICENSE).
