--!strict

return function(T: any, RobloxMock: any)
    local describe, it, expect = T.describe, T.it, T.expect

    describe("CommandRegistry", function()
        it(
            "enforces RBAC, supports --dry-run, parses quoted strings, and audits executions",
            function()
                local env = RobloxMock.createEnvironment(".")
                local Bootstrap = env.requireServer("Bootstrap")
                local app = Bootstrap.create({
                    store = env.store,
                    clock = env.clock,
                    wallClock = env.wallClock,
                    sleep = function() end,
                    bindLifecycle = false,
                    enableAutosaveLoop = false,
                })

                app.state:loadPlayer(500)

                -- Regular player denied admin command
                local denied = app.commands:execute("state.add 500 coins 100", {
                    userId = 200,
                    name = "PlayerTwo",
                    role = "player",
                })
                expect(denied.ok).toBe(false)
                expect(denied.error).toContain("Permission denied")

                -- Admin dry-run does NOT mutate state
                local dry = app.commands:execute("state.add 500 coins 300 --dry-run", {
                    userId = 1,
                    name = "AdminOne",
                    role = "admin",
                })
                expect(dry.ok).toBe(true)
                expect(dry.dryRun).toBe(true)
                expect(dry.output.after).toBe(400)
                expect(app.state:getSnapshot(500).data.coins).toBe(100)

                -- Admin real execution mutates state
                local real = app.commands:execute("state.add 500 coins 300", {
                    userId = 1,
                    name = "AdminOne",
                    role = "admin",
                })
                expect(real.ok).toBe(true)
                expect(app.state:getSnapshot(500).data.coins).toBe(400)

                -- Quoted argument handling on help
                local helpRes = app.commands:execute('help "state.add"', {
                    userId = 200,
                    name = "PlayerTwo",
                    role = "player",
                })
                expect(helpRes.ok).toBe(true)
                expect(helpRes.output.name).toBe("state.add")

                -- Audit log captured every attempt
                local audit = app.commands:getAuditLog(10)
                expect(#audit).toBe(4)
            end
        )
    end)

    describe("RemoteRouter", function()
        it("blocks malformed payloads, unknown actions, and enforces rate limits", function()
            local env = RobloxMock.createEnvironment(".")
            local Bootstrap = env.requireServer("Bootstrap")
            local app = Bootstrap.create({
                store = env.store,
                clock = env.clock,
                wallClock = env.wallClock,
                sleep = function() end,
                bindLifecycle = false,
                enableAutosaveLoop = false,
            })

            local p = { UserId = 300, Name = "Alice" }
            app.state:loadPlayer(300)

            -- Unknown action blocked
            local unk = app.router:dispatch(p, { action = "exploit.give_all" })
            expect(unk.ok).toBe(false)
            expect(unk.error).toContain("Unknown action")

            -- Unknown envelope key blocked
            local extraKey = app.router:dispatch(p, { action = "diag.ping", hacked = 1 })
            expect(extraKey.ok).toBe(false)

            -- Valid bonus claim works once, duplicate blocked
            local claim1 = app.router:dispatch(p, {
                action = "state.claim_bonus",
                payload = { bonusKey = "daily_checkin" },
            })
            expect(claim1.ok).toBe(true)
            expect(claim1.data.coins).toBe(150)

            local claim2 = app.router:dispatch(p, {
                action = "state.claim_bonus",
                payload = { bonusKey = "daily_checkin" },
            })
            expect(claim2.ok).toBe(false)
            expect(claim2.error).toContain("already claimed")

            -- Flood triggers rate limit (capacity = 12)
            local throttled = false
            for _ = 1, 20 do
                local res = app.router:dispatch(p, { action = "diag.ping" })
                if not res.ok and string.find(res.error or "", "Rate limit", 1, true) then
                    throttled = true
                    break
                end
            end
            expect(throttled).toBe(true)
        end)
    end)

    describe("Integration & DebugConsole", function()
        it(
            "runs full server lifecycle, client console history/autocomplete, and clean shutdown",
            function()
                local env = RobloxMock.createEnvironment(".")
                local Bootstrap = env.requireServer("Bootstrap")
                local DebugConsole = env.requireClient("DebugConsole")

                local app = Bootstrap.create({
                    store = env.store,
                    adminUserIds = { [9001] = "owner" },
                    clock = env.clock,
                    wallClock = env.wallClock,
                    sleep = function() end,
                    bindLifecycle = true,
                    enableAutosaveLoop = false,
                })
                app:start()

                local owner = env.simulateJoin(9001, "DevOwner")
                expect(app.state:hasPlayer(9001)).toBe(true)

                local dispatchFn = env.services.ReplicatedStorage.ForgeCoreRemotes.Dispatch
                local console = DebugConsole.new(function(envelope: any)
                    return dispatchFn:InvokeServer(owner, envelope)
                end)

                local ac = console:autocomplete("diag.")
                expect(#ac).toBe(4)

                local healthResp = console:run("diag.health")
                expect(healthResp.ok).toBe(true)
                local formatted = console:formatResponse(healthResp)
                expect(formatted).toContain("ForgeCore")

                local falseFormatted = console:formatResponse({
                    ok = true,
                    action = "admin.command",
                    traceId = "fmt-1",
                    data = {
                        command = "state.get",
                        dryRun = false,
                        elapsedMs = 0,
                        output = { onboardingComplete = false },
                    },
                })
                expect(falseFormatted).toContain("onboardingComplete = false")

                expect(console:run("state.add 9001 coins 250").ok).toBe(true)
                expect(console:historyPrev()).toBe("state.add 9001 coins 250")
                expect(console:historyPrev()).toBe("diag.health")

                -- Shutdown flushes state and releases session lock
                env.triggerClose()
                local persisted = env.store:getRaw("player_9001")
                expect(persisted.data.coins).toBe(350)
                expect(persisted.sessionLock).toBeNil()
            end
        )
    end)
end
