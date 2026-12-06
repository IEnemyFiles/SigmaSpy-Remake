# Remake-Spy

# How To Use 
```
loadstring(game:HttpGet("https://github.com/IEnemyFiles/SigmaSpy-Remake/releases/download/latest/Main.lua"))()
```

## UI: ReGui -> ImGuiUI
- `src/lib/Ui.lua` rewritten as an immediate-mode ImGuiUI UI (remote list, remote info, editor, options, console, pop-out editors, connection viewer, message boxes).
- ImGuiUI is downloaded in `Ui:Init` (never at require time, so Actors don't load it). `Configuration.ImGuiUrls` is tried in order; set `ImGuiUrl` to force one.
- Font is embedded in ImGuiUI, so the ProggyClean download / `Ui:SetFontFile` is gone.
- UI renders into `gethui()` (fallback CoreGui, then PlayerGui).
- Unsupported executor: the message box is now actually shown before the UI closes.

## Bug fixes
- Hook.lua: `hookmetamethod` / `oth.hook` path gave the game the callback's packed table (or nothing) instead of real return values; now wrapped in `HookMiddle`.
- Hook.lua: `OriginalFunc` was a global inside its own initializer (`HookRemoteTypeIndex`), so return values were never captured.
- Hook.lua: `HookClientInvoke` fallback was unreachable; `on_actor_state_created` crashed when it was a function; `C stack overflow` check crashed on non-string errors.
- Files.lua: folder was `"Sigma spy"` in paths but `"Sigma Spy"` on disk (breaks on case-sensitive systems).
- Files.lua: `Ui` was compiled into every Actor (and downloaded the UI there) -> excluded from Actor code.
- Files.lua: non-2xx responses are rejected instead of being executed as code.
- Communication.lua: weak-valued queue let the GC delete packets; queue was processed LIFO.
- Ui log queue: removing while iterating skipped entries; weak queue dropped logs.
- Process.lua: `FilterConnections` returned raw connections, the viewer read a non-existent `.Script`.
- Generation.lua: parser is fetched through `Files:UrlFetch` (not `game:HttpGet`) with real error messages; value swaps now use the call timestamp.

## Roblox-Parser (Main.luau)
- `UDim` generated `UDim2.new`.
- `PhysicalProperties` generated invalid code (stray quote + missing `)`).
- `Font` / `ColorSequenceKeypoint` generated invalid code.
- Vectors / CFrames were rounded to integers (rotations destroyed) -> 3 decimals.
- Strings: backslashes were not escaped; `[[ ]]` form could break -> always valid now.
- `MakeName` pattern contained an invalid range (`+-(`).

## Build
- `Dist/Main.lua` here is built WITHOUT darklua minification (works the same). Your CI rebuilds the minified one.
