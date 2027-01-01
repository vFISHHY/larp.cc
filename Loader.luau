--!nocheck
-- larp.cc all-in-one loader.
--
-- One loadstring for every supported game:
--   loadstring(game:HttpGet("https://raw.githubusercontent.com/vFISHHY/larp.cc/main/Loader.luau"))()
--
-- Picks the script by the current placeId and runs it. Re-run the loadstring
-- after switching games; each script replaces its own previous copy.
--
-- Supported places (verified builds):
--   Realistic Basketball  MyCourt   134449897209783 (v240)
--                         Park      116959115391591 (v194)
--                         Park      72035145778779  (v398)
--                         Blacktop  71756907519503  (v9)
--   Steal And Run         111313198658501 (v1637)
--
-- Any other place only prints a warning and runs nothing.

local BASE_URL = "https://raw.githubusercontent.com/vFISHHY/larp.cc/main/"

local SCRIPTS = {
    [134449897209783] = { game = "Realistic Basketball", file = "RealisticBasketball.luau" },
    [116959115391591] = { game = "Realistic Basketball", file = "RealisticBasketball.luau" },
    [72035145778779] = { game = "Realistic Basketball", file = "RealisticBasketball.luau" },
    [71756907519503] = { game = "Realistic Basketball", file = "RealisticBasketball.luau" },
    [111313198658501] = { game = "Steal And Run", file = "StealAndRun.luau" },
}

local placeId = game.PlaceId
local entry = SCRIPTS[placeId]
if not entry then
    warn(string.format(
        "[larp.cc] place %d is not in the loader list; nothing executed. Supported: Realistic Basketball (4 places), Steal And Run (111313198658501)",
        placeId
    ))
    return
end

local url = BASE_URL .. entry.file .. "?v=" .. tostring(os.time())
local ok, source = pcall(game.HttpGet, game, url)
if not ok or type(source) ~= "string" or source == "" then
    warn("[larp.cc] failed to download " .. entry.file .. ": " .. tostring(source))
    return
end

local chunk, compileError = loadstring(source)
if type(chunk) ~= "function" then
    warn("[larp.cc] failed to compile " .. entry.file .. ": " .. tostring(compileError))
    return
end

print(string.format("[larp.cc] %s (place %d, v%d): running %s", entry.game, placeId, game.PlaceVersion, entry.file))
chunk()
