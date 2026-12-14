--[[
    This module handles the work behind Call.compile for Solana by turning
    the bytes an instruction's data starts with and its argument types into
    a reusable description, containing the prefix and a tree of parameter
    descriptors that the kernel can read without parsing type strings. The
    kernel (kernel/solana/lua_borsh.zig) writes each call's values against it
    in Borsh, the format most Solana programs read.

    Solana has no rule for the prefix: each program picks its own, such as a
    one-byte tag for SPL Token or the first eight bytes of
    sha256("global:<name>") for Anchor programs. It is given as raw bytes and
    kept as it is.

    Types follow Rust's spelling, with optional whitespace between tokens:

    type   := scalar | 'vec<' type '>' | 'option<' type '>'
            | '[' type ';' digits ']' | '(' [type (',' type)*] ')'
    scalar := u8 | u16 | u32 | u64 | u128 | i8 | i16 | i32 | i64 | i128
            | bool | pubkey | string | bytes

    A parenthesized list is a struct: its fields in order, as Borsh writes a
    struct or a tuple.
    https://borsh.io
]]--
local M = {}

-- Type tags read by kernel/solana/lua_borsh.zig.
local BORSH = {
    UINT = 1, INT = 2, BOOL = 3, PUBKEY = 4, STRING = 5,
    BYTES = 6, VEC = 7, ARRAY = 8, OPTION = 9, STRUCT = 10,
}
M.BORSH = BORSH

local elementary = {
    bool = BORSH.BOOL, pubkey = BORSH.PUBKEY,
    string = BORSH.STRING, bytes = BORSH.BYTES,
}

local function scalar(token)
    local kind = elementary[token]
    if kind then return { kind = kind } end

    local sign, width = token:match("^([ui])([0-9]+)$")
    local bits = tonumber(width)
    assert(sign and (bits == 8 or bits == 16 or bits == 32 or bits == 64 or bits == 128)
        and width == tostring(bits), "Unsupported Borsh type: " .. token)
    return { kind = sign == "u" and BORSH.UINT or BORSH.INT, bits = bits }
end

-- Recursive descent; whitespace may separate tokens.
local function parse(source)
    assert(type(source) == "string", "Borsh type must be a string")
    local text = source
    local pos = 1

    local function skip()
        pos = text:find("[^%s]", pos) or #text + 1
    end

    local function consume(literal)
        skip()
        if text:sub(pos, pos + #literal - 1) ~= literal then return false end
        pos = pos + #literal
        return true
    end

    local function expect(literal)
        assert(consume(literal), "Expected '" .. literal .. "' at byte " .. pos .. " in " .. text)
    end

    local function parse_type(depth)
        assert(depth <= 64, "Borsh type exceeds maximum depth (64)")
        if consume("(") then
            local components = {}
            if not consume(")") then
                repeat
                    components[#components + 1] = parse_type(depth + 1)
                until not consume(",")
                expect(")")
            end
            return { kind = BORSH.STRUCT, components = components }
        end

        if consume("[") then
            local element = parse_type(depth + 1)
            expect(";")
            skip()
            local digits = text:match("^[0-9]+", pos)
            assert(digits, "Expected array length at byte " .. pos .. " in " .. text)
            pos = pos + #digits
            local length = math.tointeger(tonumber(digits))
            assert(length and tostring(length) == digits, "Invalid array length: " .. digits)
            expect("]")
            return { kind = BORSH.ARRAY, element = element, length = length }
        end

        skip()
        local token = text:match("^[a-z]+[0-9]*", pos)
        assert(token, "Expected Borsh type at byte " .. pos .. " in " .. text)
        pos = pos + #token
        if token == "vec" or token == "option" then
            expect("<")
            local element = parse_type(depth + 1)
            expect(">")
            return { kind = token == "vec" and BORSH.VEC or BORSH.OPTION, element = element }
        end
        return scalar(token)
    end

    local node = parse_type(1)
    skip()
    assert(pos == #text + 1, "Unexpected input at byte " .. pos .. " in " .. text)
    return node
end

-- Compile a prefix and argument types into a value-independent description.
-- Vecs, arrays and options have element; arrays have length; structs have
-- components; integers have bits.
function M.compile(prefix, types)
    assert(type(prefix) == "string", "Prefix must be a string of raw bytes")
    assert(type(types) == "table", "Parameters must be an array of Borsh types")
    local count = 0
    for key in pairs(types) do
        assert(type(key) == "number" and key % 1 == 0 and key >= 1,
            "Invalid parameter index")
        count = count + 1
    end

    local params = {}
    for i = 1, count do
        assert(rawget(types, i) ~= nil, "Sparse parameters")
        params[i] = parse(types[i])
    end
    return { prefix = prefix, params = params }
end

return M
