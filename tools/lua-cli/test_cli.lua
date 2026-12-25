-- test_cli.lua
-- Smoke test suite for the portable LuaJIT / Lua CLI tools.

local function run_cmd(cmd)
    local wrapped = cmd
    if package.config:sub(1, 1) == "\\" then
        wrapped = '"' .. cmd .. '"'
    end
    local ok, _why, code = os.execute(wrapped)
    -- Handle both Lua 5.1/LuaJIT (numeric exit code) and Lua 5.2+ (bool, reason, code)
    if type(ok) == "number" then
        return ok
    end
    if ok == true then
        return 0
    end
    return code or 1
end

local interp = (arg and arg[-1]) or "luajit"
local tmpJsonl = "logs/cli_test_sample.jsonl"
local tmpBad = "logs/cli_test_bad.luau"

-- Ensure logs directory exists via cross-platform command
if package.config:sub(1, 1) == "\\" then
    os.execute('if not exist logs mkdir logs')
else
    os.execute('mkdir -p logs')
end

local fh = assert(io.open(tmpJsonl, "w"))
fh:write('{"seq":1,"timestamp":1000,"level":"INFO","component":"Bootstrap","message":"Started","traceId":"t1"}\n')
fh:write('{"seq":2,"timestamp":1001,"level":"WARN","component":"DataStoreAdapter","message":"Transient DataStore error; retrying","traceId":"t2"}\n')
fh:write('{"seq":3,"timestamp":1002,"level":"WARN","component":"RemoteRouter","message":"Rejected remote request","traceId":"t3"}\n')
fh:close()

local badFh = assert(io.open(tmpBad, "w"))
badFh:write('local x = loadstring("return 1")\nwait(1)\n')
badFh:close()

local failures = 0
local function check(name, cmd, expectZero)
    local code = run_cmd(cmd)
    local ok = expectZero and (code == 0) or (not expectZero and code ~= 0)
    if ok then
        print("  PASS  " .. name .. " (exit=" .. tostring(code) .. ")")
    else
        print("  FAIL  " .. name .. " (exit=" .. tostring(code) .. ")")
        failures = failures + 1
    end
end

print("=== LuaJIT / Lua CLI Tool Verification ===")
check("log_analyzer text mode", string.format('"%s" tools/lua-cli/log_analyzer.lua "%s"', interp, tmpJsonl), true)
check("log_analyzer json mode", string.format('"%s" tools/lua-cli/log_analyzer.lua "%s" --format json', interp, tmpJsonl), true)
check("log_analyzer max-warn breach exits non-zero", string.format('"%s" tools/lua-cli/log_analyzer.lua "%s" --max-warn 1', interp, tmpJsonl), false)
check("config_checker passes clean src/", string.format('"%s" tools/lua-cli/config_checker.lua src', interp), true)
check("config_checker catches bad sample", string.format('"%s" tools/lua-cli/config_checker.lua "%s"', interp, tmpBad), false)

os.remove(tmpJsonl)
os.remove(tmpBad)

if failures > 0 then
    print(string.format("\nCLI Tests FAILED (%d failure(s))", failures))
    os.exit(1)
end
print("\nCLI Tests Summary: 5 passed, 0 failed")
