--!strict
-- Lune test runner: executes all ForgeCore Luau specs against unmodified src/ modules.

local process = require("@lune/process")
local RobloxMock = require("../mocks/RobloxMock")
local TestRunner = require("../tests/TestRunner")

local coreSpec = require("../tests/Core.spec")
local dataSpec = require("../tests/DataAndState.spec")
local cmdSpec = require("../tests/CommandsAndRemotes.spec")

print("=== ForgeCore Test Suite (Lune + Mocked Roblox DataModel) ===")
coreSpec(TestRunner, RobloxMock)
dataSpec(TestRunner, RobloxMock)
cmdSpec(TestRunner, RobloxMock)

local _passed, failed = TestRunner.run()
if failed > 0 then
    process.exit(1)
end
