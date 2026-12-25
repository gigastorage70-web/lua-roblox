--!strict

local TestRunner = {}

type TestCase = {
    suite: string,
    name: string,
    fn: () -> (),
}

local cases: { TestCase } = {}
local currentSuite = "default"

local function deepEqual(a: any, b: any): boolean
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, v in pairs(a) do
        if not deepEqual(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

function TestRunner.describe(name: string, fn: () -> ())
    local prev = currentSuite
    currentSuite = name
    fn()
    currentSuite = prev
end

function TestRunner.it(name: string, fn: () -> ())
    table.insert(cases, {
        suite = currentSuite,
        name = name,
        fn = fn,
    })
end

function TestRunner.expect(actual: any)
    return {
        toBe = function(expected: any)
            if actual ~= expected then
                error(string.format("Expected %s, got %s", tostring(expected), tostring(actual)), 2)
            end
        end,
        toEqual = function(expected: any)
            if not deepEqual(actual, expected) then
                error(
                    string.format(
                        "Expected deep equal (%s vs %s)",
                        tostring(expected),
                        tostring(actual)
                    ),
                    2
                )
            end
        end,
        toBeTruthy = function()
            if not actual then
                error(string.format("Expected truthy value, got %s", tostring(actual)), 2)
            end
        end,
        toBeFalsy = function()
            if actual then
                error(string.format("Expected falsy value, got %s", tostring(actual)), 2)
            end
        end,
        toBeNil = function()
            if actual ~= nil then
                error(string.format("Expected nil, got %s", tostring(actual)), 2)
            end
        end,
        toBeGreaterThan = function(n: number)
            if type(actual) ~= "number" or actual <= n then
                error(string.format("Expected %s > %s", tostring(actual), tostring(n)), 2)
            end
        end,
        toContain = function(substr: string)
            if type(actual) ~= "string" or string.find(actual, substr, 1, true) == nil then
                error(string.format("Expected '%s' to contain '%s'", tostring(actual), substr), 2)
            end
        end,
        toThrow = function()
            local ok = pcall(actual)
            if ok then
                error("Expected function to throw an error, but it succeeded", 2)
            end
        end,
    }
end

function TestRunner.run(): (number, number)
    local passed = 0
    local failed = 0
    local lastSuite = ""
    local startAll = os.clock()

    for _, tc in ipairs(cases) do
        if tc.suite ~= lastSuite then
            print("\n[" .. tc.suite .. "]")
            lastSuite = tc.suite
        end
        local t0 = os.clock()
        local ok, err = pcall(tc.fn)
        local ms = (os.clock() - t0) * 1000
        if ok then
            passed += 1
            print(string.format("  PASS  %s (%.2fms)", tc.name, ms))
        else
            failed += 1
            print(string.format("  FAIL  %s -> %s", tc.name, tostring(err)))
        end
    end

    local totalMs = (os.clock() - startAll) * 1000
    print(string.format("\nSummary: %d passed, %d failed (%.2fms)", passed, failed, totalMs))
    table.clear(cases)
    return passed, failed
end

return TestRunner
