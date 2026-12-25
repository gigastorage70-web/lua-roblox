--!strict

local Bootstrap = require(script.Parent.Bootstrap)

local app = Bootstrap.create({
    echoLogs = true,
    bindLifecycle = true,
    enableAutosaveLoop = true,
})

app:start()
