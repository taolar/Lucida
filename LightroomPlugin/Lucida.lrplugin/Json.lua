local J = {}
local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function encode(v)
    local t = type(v)
    if v == nil then return 'null' end
    if t == 'boolean' or t == 'number' then return tostring(v) end
    if t == 'string' then
        return '"' .. v:gsub('[%z\1-\31\\"]', function(c) return escapes[c] or string.format('\\u%04x', c:byte()) end) .. '"'
    end
    local n, list = 0, true
    for k in pairs(v) do
        if type(k) ~= 'number' or k < 1 or k % 1 ~= 0 then list = false break end
        if k > n then n = k end
    end
    local out = {}
    if list then
        for i = 1, n do out[i] = encode(v[i]) end
        return '[' .. table.concat(out, ',') .. ']'
    end
    for k, val in pairs(v) do out[#out + 1] = encode(tostring(k)) .. ':' .. encode(val) end
    return '{' .. table.concat(out, ',') .. '}'
end

local function decode(s)
    local i = 1
    local function ws() i = s:match('^%s*()', i) end
    local value
    local function str()
        i = i + 1
        local out = {}
        while i <= #s do
            local c = s:sub(i, i)
            if c == '"' then i = i + 1 return table.concat(out) end
            if c == '\\' then
                local n = s:sub(i + 1, i + 1)
                if n == 'u' then
                    local h = tonumber(s:sub(i + 2, i + 5), 16)
                    if h < 128 then out[#out + 1] = string.char(h)
                    elseif h < 2048 then out[#out + 1] = string.char(192 + math.floor(h / 64), 128 + h % 64)
                    else out[#out + 1] = string.char(224 + math.floor(h / 4096), 128 + math.floor(h / 64) % 64, 128 + h % 64) end
                    i = i + 6
                else
                    out[#out + 1] = ({ b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' })[n] or n
                    i = i + 2
                end
            else
                out[#out + 1] = c
                i = i + 1
            end
        end
        error('unterminated JSON string')
    end
    function value()
        ws()
        local c = s:sub(i, i)
        if c == '"' then return str() end
        if c == '{' then
            i = i + 1; ws()
            local o = {}
            if s:sub(i, i) == '}' then i = i + 1 return o end
            while true do
                ws(); local k = str(); ws(); assert(s:sub(i, i) == ':'); i = i + 1
                o[k] = value(); ws()
                local ch = s:sub(i, i); i = i + 1
                if ch == '}' then return o end
                assert(ch == ',')
            end
        end
        if c == '[' then
            i = i + 1; ws()
            local a = {}
            if s:sub(i, i) == ']' then i = i + 1 return a end
            while true do
                a[#a + 1] = value(); ws()
                local ch = s:sub(i, i); i = i + 1
                if ch == ']' then return a end
                assert(ch == ',')
            end
        end
        if s:sub(i, i + 3) == 'true' then i = i + 4 return true end
        if s:sub(i, i + 4) == 'false' then i = i + 5 return false end
        if s:sub(i, i + 3) == 'null' then i = i + 4 return nil end
        local n, j = s:match('^(-?%d+%.?%d*[eE]?[+-]?%d*)()', i)
        assert(n and #n > 0, 'invalid JSON at ' .. i)
        i = j
        return tonumber(n)
    end
    return value()
end

J.encode = encode
J.decode = decode
return J
