--!strict

return function(T: any, RobloxMock: any)
    local describe, it, expect = T.describe, T.it, T.expect

    describe("DataStoreAdapter", function()
        it("retries transient failures with exponential backoff and succeeds", function()
            local env = RobloxMock.createEnvironment(".")
            local Logger = env.requireShared("Logger")
            local EventBus = env.requireShared("EventBus")
            local DataStoreAdapter = env.requireServer("DataStoreAdapter")

            local logger = Logger.new({ clock = env.clock })
            local bus = EventBus.new(logger)
            local sleeps: { number } = {}
            env.store:injectFailures("player_42", 2, "502: transient failure")

            local adapter = DataStoreAdapter.new({
                store = env.store,
                logger = logger,
                bus = bus,
                clock = env.wallClock,
                sleep = function(sec: number)
                    table.insert(sleeps, sec)
                end,
                random = function()
                    return 0.0
                end,
            })

            local res = adapter:loadPlayer(42)
            expect(res.ok).toBe(true)
            expect(res.value.attempts).toBe(3)
            expect(res.value.isNew).toBe(true)
            expect(#sleeps).toBe(2)
            expect(sleeps[2]).toBeGreaterThan(sleeps[1])
            expect(adapter:getStats().retries).toBe(2)
        end)

        it("migrates legacy v1 flat records (gold -> coins) to schema v2", function()
            local env = RobloxMock.createEnvironment(".")
            local DataStoreAdapter = env.requireServer("DataStoreAdapter")
            env.store:seed("player_77", {
                schemaVersion = 1,
                gold = 550,
                level = 12,
            })

            local adapter = DataStoreAdapter.new({
                store = env.store,
                clock = env.wallClock,
                sleep = function() end,
            })

            local res = adapter:loadPlayer(77)
            expect(res.ok).toBe(true)
            expect(res.value.migratedFrom).toBe(1)
            expect(res.value.data.schemaVersion).toBe(2)
            expect(res.value.data.coins).toBe(550)
            expect(res.value.data.level).toBe(12)
            expect(res.value.data.role).toBe("player")
        end)

        it("blocks concurrent load when foreign session lock is active", function()
            local env = RobloxMock.createEnvironment(".")
            local DataStoreAdapter = env.requireServer("DataStoreAdapter")
            env.store:seed("player_99", {
                data = {
                    schemaVersion = 2,
                    coins = 900,
                    level = 4,
                    xp = 10,
                    role = "player",
                    flags = {},
                    updatedAt = env.wallClock(),
                },
                sessionLock = {
                    jobId = "other-server-job",
                    timestamp = env.wallClock(),
                },
            })

            local adapter = DataStoreAdapter.new({
                store = env.store,
                jobId = "this-server-job",
                clock = env.wallClock,
                maxRetries = 1,
                sleep = function() end,
            })

            local res = adapter:loadPlayer(99)
            expect(res.ok).toBe(false)
            expect(res.error).toContain("Session lock")
            expect(adapter:getStats().lockConflicts).toBe(1)
        end)
    end)

    describe("StateManager", function()
        it(
            "validates patches, emits diffs, saves dirty entries, and releases lock on unload",
            function()
                local env = RobloxMock.createEnvironment(".")
                local EventBus = env.requireShared("EventBus")
                local DataStoreAdapter = env.requireServer("DataStoreAdapter")
                local StateManager = env.requireServer("StateManager")

                local bus = EventBus.new()
                local adapter = DataStoreAdapter.new({
                    store = env.store,
                    bus = bus,
                    clock = env.wallClock,
                    sleep = function() end,
                })
                local state = StateManager.new({
                    adapter = adapter,
                    bus = bus,
                    clock = env.wallClock,
                })

                local diffCount = 0
                bus:subscribe("state.changed", function(evt: any)
                    diffCount += 1
                    expect(evt.changes.coins.to).toBe(250)
                end)

                expect(state:loadPlayer(101).ok).toBe(true)

                -- Invalid negative coins rejected
                local bad = state:applyPatch(101, { coins = -50 }, "test")
                expect(bad.ok).toBe(false)

                -- Invalid unknown field rejected
                local bad2 = state:applyPatch(101, { hackedField = true } :: any, "test")
                expect(bad2.ok).toBe(false)

                -- Valid increment triggers diff and dirty flag
                local inc = state:increment(101, "coins", 150, "quest")
                expect(inc.ok).toBe(true)
                expect(inc.value.data.coins).toBe(250)
                expect(inc.value.dirty).toBe(true)
                expect(diffCount).toBe(1)

                -- Snapshot mutation does not corrupt internal state
                local snap = state:getSnapshot(101)
                snap.data.coins = 999999
                expect(state:getSnapshot(101).data.coins).toBe(250)

                -- Unload flushes and clears sessionLock
                expect(state:unloadPlayer(101, true).ok).toBe(true)
                expect(state:hasPlayer(101)).toBe(false)

                local persisted = env.store:getRaw("player_101")
                expect(persisted.data.coins).toBe(250)
                expect(persisted.sessionLock).toBeNil()
            end
        )
    end)
end
