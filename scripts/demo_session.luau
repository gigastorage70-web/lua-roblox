--!strict
-- Simulated server session demonstrating migration, retry recovery, exploit defense, and JSONL export.

local fs = require("@lune/fs")
local RobloxMock = require("../mocks/RobloxMock")

local env = RobloxMock.createEnvironment(".")
local Bootstrap = env.requireServer("Bootstrap")
local DebugConsole = env.requireClient("DebugConsole")

-- Seed a legacy v1 record and inject 2 transient DataStore failures to showcase migration + retry.
env.store:seed("player_1001", {
    schemaVersion = 1,
    gold = 750,
    level = 5,
})
env.store:injectFailures("player_1001", 2, "502: Simulated Roblox DataStore outage")

local app = Bootstrap.create({
    store = env.store,
    adminUserIds = { [9001] = "owner" },
    clock = env.clock,
    wallClock = env.wallClock,
    sleep = function(sec: number)
        env.advance(sec)
    end,
    random = function()
        return 0.1
    end,
    bindLifecycle = true,
    enableAutosaveLoop = false,
})

print("=== ForgeCore Interactive Demo Session ===")
app:start()

local veteran = env.simulateJoin(1001, "VeteranPlayer")
local owner = env.simulateJoin(9001, "StudioOwner")

local dispatchFn = env.services.ReplicatedStorage.ForgeCoreRemotes.Dispatch
local console = DebugConsole.new(function(envelope: any)
    return dispatchFn:InvokeServer(owner, envelope)
end)

print("\n-- 1) Veteran v1->v2 migration + retry result --")
local vetSnap = app.state:getSnapshot(1001)
print(
    string.format(
        "Loaded userId=1001 coins=%d level=%d schemaVersion=%d",
        vetSnap.data.coins,
        vetSnap.data.level,
        vetSnap.data.schemaVersion
    )
)

print("\n-- 2) Validated remote bonus claim + replay protection --")
local c1 = dispatchFn:InvokeServer(
    veteran,
    { action = "state.claim_bonus", payload = { bonusKey = "daily_checkin" } }
)
local c2 = dispatchFn:InvokeServer(
    veteran,
    { action = "state.claim_bonus", payload = { bonusKey = "daily_checkin" } }
)
print("First claim:", c1.ok, "coins=", c1.data and c1.data.coins)
print("Replay claim:", c2.ok, "error=", c2.error)

print("\n-- 3) Exploit / malformed payload defense --")
local bad1 = dispatchFn:InvokeServer(
    veteran,
    { action = "state.claim_bonus", payload = { bonusKey = "daily_checkin", hacked = true } }
)
local bad2 = dispatchFn:InvokeServer(
    veteran,
    { action = "admin.command", payload = { input = "state.reset 1001" } }
)
print("Extra field:", bad1.ok, bad1.error)
print("Unauth reset:", bad2.ok, bad2.error)

print("\n-- 4) Admin Debug Console (dry-run -> apply -> health) --")
print(console:formatResponse(console:run("state.add 1001 coins 500 --dry-run")))
print(console:formatResponse(console:run("state.add 1001 coins 500")))
print(console:formatResponse(console:run("diag.health")))

print("\n-- 5) Graceful shutdown & lock release --")
env.triggerClose()
local raw = env.store:getRaw("player_1001")
print(
    string.format("Persisted coins=%d, sessionLock=%s", raw.data.coins, tostring(raw.sessionLock))
)

if not fs.isDir("logs") then
    fs.writeDir("logs")
end
local jsonl = app.logger:exportJSONL(env.jsonEncode)
fs.writeFile("logs/demo_session.jsonl", jsonl .. "\n")
print("\nExported structured JSONL logs -> logs/demo_session.jsonl")
