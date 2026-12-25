--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")
local Config = require(Shared.Config)
local DebugConsole = require(script.Parent.DebugConsole)

local remotesFolder = ReplicatedStorage:WaitForChild(Config.REMOTE.folderName)
local dispatchFn = remotesFolder:WaitForChild(Config.REMOTE.dispatchFunctionName) :: RemoteFunction
local serverEvent = remotesFolder:WaitForChild(Config.REMOTE.eventName) :: RemoteEvent

local console = DebugConsole.new(function(envelope)
    return dispatchFn:InvokeServer(envelope)
end)

serverEvent.OnClientEvent:Connect(function(packet)
    if type(packet) == "table" and packet.topic == "state.changed" then
        print(string.format("[ForgeCore] State synced (rev %s)", tostring(packet.revision)))
    end
end)

-- Example ping check on client bootstrap; console can be wired to any custom UI or TextBox.
local ping = dispatchFn:InvokeServer({
    action = "diag.ping",
    payload = { nonce = "client-boot" },
})
if ping and ping.ok then
    print(console:formatResponse(ping))
end
