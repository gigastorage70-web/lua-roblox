--!strict

return function(T: any, RobloxMock: any)
    local describe, it, expect = T.describe, T.it, T.expect

    describe("Signal", function()
        it("connects, fires multiple args, disconnects safely during Fire", function()
            local env = RobloxMock.createEnvironment(".")
            local Signal = env.requireShared("Signal")
            local sig = Signal.new()
            local log: { string } = {}
            local conn1: any
            conn1 = sig:Connect(function(a: string, b: number)
                table.insert(log, a .. ":" .. tostring(b))
                conn1:Disconnect()
            end)
            sig:Connect(function(a: string, b: number)
                table.insert(log, "second:" .. a .. ":" .. tostring(b))
            end)
            sig:Once(function(a: string)
                table.insert(log, "once:" .. a)
            end)

            sig:Fire("hi", 7)
            sig:Fire("bye", 8)

            expect(#log).toBe(4)
            expect(log[1]).toBe("hi:7")
            expect(log[2]).toBe("second:hi:7")
            expect(log[3]).toBe("once:hi")
            expect(log[4]).toBe("second:bye:8")
            expect(sig:GetListenerCount()).toBe(1)
        end)

        it("isolates throwing listeners and reports errors via onError", function()
            local env = RobloxMock.createEnvironment(".")
            local Signal = env.requireShared("Signal")
            local caught: { string } = {}
            local reached = false
            local sig = Signal.new({
                onError = function(msg: string)
                    table.insert(caught, msg)
                end,
            })
            sig:Connect(function()
                error("boom")
            end)
            sig:Connect(function()
                reached = true
            end)
            sig:Fire()
            expect(reached).toBe(true)
            expect(#caught).toBe(1)
            expect(caught[1]).toContain("boom")
        end)
    end)

    describe("Janitor", function()
        it("cleans up functions, Disconnect, Destroy in LIFO order", function()
            local env = RobloxMock.createEnvironment(".")
            local Janitor = env.requireShared("Janitor")
            local order: { string } = {}
            local j = Janitor.new()
            j:add(function()
                table.insert(order, "fn")
            end, "fn")
            j:add({
                Disconnect = function()
                    table.insert(order, "disc")
                end,
            }, "conn")
            j:add({
                Destroy = function()
                    table.insert(order, "destroy")
                end,
            }, "obj")

            expect(j:count()).toBe(3)
            local cleaned = j:cleanup()
            expect(cleaned).toBe(3)
            expect(j:count()).toBe(0)
            expect(order).toEqual({ "destroy", "disc", "fn" })
        end)
    end)

    describe("Logger", function()
        it("buffers up to capacity, filters queries, and exports JSONL", function()
            local env = RobloxMock.createEnvironment(".")
            local Logger = env.requireShared("Logger")
            local logger = Logger.new({ maxEntries = 10, clock = env.clock })

            for i = 1, 14 do
                logger:info("Comp", "msg-" .. tostring(i), { idx = i }, "tr-" .. tostring(i))
            end
            logger:error("Net", "timeout", { code = 504 }, "tr-err")

            local stats = logger:getStats()
            expect(stats.BUFFERED).toBe(10)
            expect(stats.ERROR).toBe(1)

            local errs = logger:query({ minLevel = "ERROR" })
            expect(#errs).toBe(1)
            expect(errs[1].component).toBe("Net")

            local jsonl = logger:exportJSONL(env.jsonEncode, { minLevel = "ERROR" })
            expect(jsonl).toContain('"level":"ERROR"')
            expect(jsonl).toContain('"traceId":"tr-err"')
        end)
    end)

    describe("RateLimiter", function()
        it("enforces token capacity, refills over time, and prunes idle keys", function()
            local env = RobloxMock.createEnvironment(".")
            local RateLimiter = env.requireShared("RateLimiter")
            local rl = RateLimiter.new({ capacity = 2, refillPerSec = 1, clock = env.clock })

            local ok1 = rl:check("u1")
            local ok2 = rl:check("u1")
            local ok3, retryAfter = rl:check("u1")
            expect(ok1).toBe(true)
            expect(ok2).toBe(true)
            expect(ok3).toBe(false)
            expect(retryAfter).toBeGreaterThan(0.5)

            env.advance(1.5)
            local ok4 = rl:check("u1")
            expect(ok4).toBe(true)

            env.advance(20)
            local pruned = rl:prune(10)
            expect(pruned).toBe(1)
        end)
    end)

    describe("Validator", function()
        it("rejects NaN, infinity, unknown keys, sparse arrays, and cyclic tables", function()
            local env = RobloxMock.createEnvironment(".")
            local Validator = env.requireShared("Validator")

            local nanVal = 0 / 0
            local okNan = Validator.validate(nanVal, { type = "number" }, "x")
            expect(okNan).toBe(false)

            local okInf = Validator.validate(math.huge, { type = "number" }, "x")
            expect(okInf).toBe(false)

            local okUnknown, errUnknown = Validator.validate(
                { a = 1, hack = true },
                { type = "table", allowUnknown = false, fields = { a = { type = "number" } } },
                "payload"
            )
            expect(okUnknown).toBe(false)
            expect(errUnknown).toContain("unexpected key")

            local sparse: any = {}
            sparse[1] = "a"
            sparse[3] = "c"
            local okSparse = Validator.validate(sparse, { type = "array" }, "arr")
            expect(okSparse).toBe(false)

            local cyclic: any = {}
            cyclic.self = cyclic
            local okCyclic, errCyclic =
                Validator.validate(cyclic, { type = "table", maxDepth = 4 }, "cyc")
            expect(okCyclic).toBe(false)
            expect(errCyclic).toContain("cyclic")
        end)
    end)

    describe("EventBus", function()
        it(
            "supports wildcard routing, priority order, middleware cancel, and error isolation",
            function()
                local env = RobloxMock.createEnvironment(".")
                local EventBus = env.requireShared("EventBus")
                local bus = EventBus.new()
                local order: { string } = {}

                bus:subscribe("state.*", function(_p: any, topic: string)
                    table.insert(order, "wild:" .. topic)
                end, 1)
                bus:subscribe("state.changed", function()
                    table.insert(order, "high")
                end, 10)
                bus:subscribe("state.changed", function()
                    error("listener exploded")
                end, 5)
                bus:use(function(topic: string, payload: any)
                    if payload and payload.blocked then
                        return false, nil
                    end
                    return true, payload
                end)

                local res = bus:emit("state.changed", { ok = true })
                expect(res.cancelled).toBe(false)
                expect(res.delivered).toBe(2)
                expect(res.errors).toBe(1)
                expect(order).toEqual({ "high", "wild:state.changed" })

                local cancelled = bus:emit("state.changed", { blocked = true })
                expect(cancelled.cancelled).toBe(true)
                expect(cancelled.delivered).toBe(0)
            end
        )
    end)
end
