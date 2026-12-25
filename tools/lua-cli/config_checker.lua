-- config_checker.lua
-- Zero-dependency portable Lua 5.1 / LuaJIT / Lua 5.4 static policy & security scanner.
-- Audits Roblox Luau source trees for strict-mode compliance, deprecated globals, and unsafe APIs.

local function is_windows()
    return package.config:sub(1, 1) == "\\"
end

local function list_files(root)
    local cmd
    if is_windows() then
        local winPath = string.gsub(root, "/", "\\")
        cmd = string.format('dir /s /b "%s" 2>nul', winPath)
    else
        cmd = string.format('find "%s" -type f 2>/dev/null', root)
    end
    local pipe = io.popen(cmd)
    if not pipe then
        return {}
    end
    local files = {}
    for line in pipe:lines() do
        if string.match(line, "%.luau$") or string.match(line, "%.lua$") then
            files[#files + 1] = line
        end
    end
    pipe:close()
    table.sort(files)
    return files
end

local function basename(path)
    return string.match(path, "[^/\\]+$") or path
end

local function check_file(path)
    local fh, err = io.open(path, "r")
    if not fh then
        return { { file = path, line = 0, severity = "ERROR", rule = "io", message = tostring(err) } }
    end

    local findings = {}
    local lines = {}
    for line in fh:lines() do
        lines[#lines + 1] = line
    end
    fh:close()

    local name = basename(path)
    if string.match(path, "%.luau$") then
        local first = lines[1] or ""
        if not string.match(first, "^%-%-!strict") then
            findings[#findings + 1] = {
                file = path,
                line = 1,
                severity = "WARN",
                rule = "strict-header",
                message = "Missing --!strict header on line 1",
            }
        end
    end

    for idx, line in ipairs(lines) do
        local stripped = string.gsub(line, "%-%-.*$", "")
        if string.match(stripped, "[^%w_%.]wait%s*%(") or string.match(stripped, "^wait%s*%(") then
            findings[#findings + 1] = {
                file = path,
                line = idx,
                severity = "WARN",
                rule = "deprecated-wait",
                message = "Use task.wait() instead of deprecated wait()",
            }
        end
        if string.match(stripped, "loadstring%s*%(") then
            findings[#findings + 1] = {
                file = path,
                line = idx,
                severity = "ERROR",
                rule = "no-loadstring",
                message = "Forbidden dynamic code execution via loadstring()",
            }
        end
        if string.match(stripped, "getfenv%s*%(") or string.match(stripped, "setfenv%s*%(") then
            findings[#findings + 1] = {
                file = path,
                line = idx,
                severity = "ERROR",
                rule = "no-fenv",
                message = "Forbidden environment mutation via getfenv/setfenv",
            }
        end
        if string.match(stripped, ":GetDataStore%s*%(") and name ~= "Bootstrap.luau" then
            findings[#findings + 1] = {
                file = path,
                line = idx,
                severity = "ERROR",
                rule = "datastore-boundary",
                message = "Direct GetDataStore() call outside Bootstrap.luau",
            }
        end
        if string.match(stripped, "%.OnServerInvoke%s*=") and name ~= "Bootstrap.luau" then
            findings[#findings + 1] = {
                file = path,
                line = idx,
                severity = "ERROR",
                rule = "remote-boundary",
                message = "Unrouted OnServerInvoke handler outside Bootstrap.luau",
            }
        end
    end

    return findings
end

local function main(argv)
    local target = argv[1] or "src"
    if target == "--help" or target == "-h" then
        print("Usage: luajit tools/lua-cli/config_checker.lua [directory]")
        return 0
    end

    local files = list_files(target)
    if #files == 0 then
        io.stderr:write("No .lua/.luau files found under: " .. target .. "\n")
        return 2
    end

    local allFindings = {}
    local errors = 0
    local warns = 0
    for _, file in ipairs(files) do
        local found = check_file(file)
        for _, f in ipairs(found) do
            allFindings[#allFindings + 1] = f
            if f.severity == "ERROR" then
                errors = errors + 1
            else
                warns = warns + 1
            end
        end
    end

    print("=== ForgeCore Security & Policy Scanner (LuaJIT/Lua CLI) ===")
    print(string.format("Scanned %d files under '%s'", #files, target))
    if #allFindings == 0 then
        print("Result: PASS (0 errors, 0 warnings)")
        return 0
    end

    for _, f in ipairs(allFindings) do
        print(string.format("  [%s][%s] %s:%d -> %s", f.severity, f.rule, f.file, f.line, f.message))
    end
    print(string.format("Result: %s (%d errors, %d warnings)", errors > 0 and "FAIL" or "WARN", errors, warns))
    return errors > 0 and 1 or 0
end

os.exit(main(arg or {}))
