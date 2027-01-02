# larp.cc

All-in-one loader for the larp.cc Roblox scripts. One loadstring picks the right
script by the place you are in.

## Usage

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/vFISHHY/larp.cc/main/Loader.luau"))()
```

Run it once in a supported place. Re-run it after switching games; each script
replaces its own previous copy (engine and menu) cleanly.

## Supported places

| Game | Place | placeId | Script |
| --- | --- | --- | --- |
| Realistic Basketball | MyCourt | `134449897209783` | `RealisticBasketball.luau` |
| Realistic Basketball | Park | `116959115391591` | `RealisticBasketball.luau` |
| Realistic Basketball | Park (v398) | `72035145778779` | `RealisticBasketball.luau` |
| Realistic Basketball | Blacktop | `71756907519503` | `RealisticBasketball.luau` |
| Steal And Run | Steal And Run | `111313198658501` | `StealAndRun.luau` |

Any other place prints `[larp.cc] place <id> is not in the loader list` and does
nothing.

## Files

- `Loader.luau` - dispatcher (the loadstring above).
- `RealisticBasketball.luau` - current larp.cc engine + menu for Realistic Basketball (same file as `RealisticBasketball_AutoGreen/LarpUI.luau` in the project).
- `StealAndRun.luau` - current larp.cc soft aim + ESP + loot/objective ESP for Steal And Run, plus an Extras tab (infinite range, wallbang, car speed modifier, RightShift menu toggle; all off by default).

## Updating

Edit the file(s) here (or copy from the project), commit and push to `main`.
The loader appends a timestamp to the script URL so GitHub's raw cache does not
serve an outdated copy.
