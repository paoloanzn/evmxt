--[[
    This module handles the work behind Call.compile for Hyperliquid by
    turning an action's type and its fields into a reusable description: the
    type, which every action starts with, and a tree of field descriptors
    that the kernel can read without parsing type strings. The kernel
    (kernel/hyperliquid/lua_action.zig) writes each call's values against it
    as a MessagePack map, which the server hashes to check the signature, and
    sends the same map as JSON.

    The server hashes its own copy of the action, with its fields in its own
    order, so fields must be listed in that order. Each field is
    "name: type", optionally followed by '?' when it may be left out:

    field  := name ':' type ['?']
    type   := (scalar | '{' field (',' field)* '}') ('[]')*
    scalar := uint | int | bool | string | decimal | address | hex<N> | nonce

    A braced list is a map of its fields; T[] is an array of T. decimal is a
    number the server reads as a string, such as a price. address is hex20:
    "0x" then N bytes in hex. nonce is filled by the kernel with the action's
    nonce, and may only be a top-level field.

    A user-signed action, such as a transfer, is signed as EIP-712 typed data
    instead of by hash. Its primary type, such as
    "HyperliquidTransaction:UsdSend", makes the compiled call user-signed.
    Its fields must then all be top-level scalars that EIP-712 can name:
    string and decimal are string, uint and nonce are uint64, address,
    hex32 is bytes32, and bool. The kernel adds hyperliquidChain first.
    https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/signing
]]--
local M = {}

-- Type tags read by kernel/hyperliquid/lua_action.zig.
local KIND = {
    UINT = 1, INT = 2, BOOL = 3, STRING = 4, DECIMAL = 5,
    HEX = 6, ARRAY = 7, STRUCT = 8, NONCE = 9,
}
M.KIND = KIND

local elementary = {
    uint = KIND.UINT, int = KIND.INT, bool = KIND.BOOL,
    string = KIND.STRING, decimal = KIND.DECIMAL, nonce = KIND.NONCE,
}

local function scalar(token)
    local kind = elementary[token]
    if kind then return { kind = kind } end
    if token == "address" then return { kind = KIND.HEX, bytes = 20 } end

    local width = token:match("^hex([0-9]+)$")
    local bytes = tonumber(width)
    assert(bytes and bytes >= 1 and bytes <= 32 and width == tostring(bytes),
        "Unsupported Hyperliquid type: " .. token)
    return { kind = KIND.HEX, bytes = bytes }
end

-- Recursive descent; whitespace may separate tokens.
local function parse(source)
    assert(type(source) == "string", "A field must be a string")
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

    local parse_type

    local function parse_field(depth, names)
        skip()
        local name = text:match("^[%a_][%w_]*", pos)
        assert(name, "Expected a field name at byte " .. pos .. " in " .. text)
        assert(not names[name], "Duplicate field: " .. name)
        names[name] = true
        pos = pos + #name
        expect(":")
        local field = { name = name, type = parse_type(depth) }
        field.optional = consume("?")
        return field
    end

    function parse_type(depth)
        assert(depth <= 64, "Hyperliquid type exceeds maximum depth (64)")
        local node
        if consume("{") then
            local fields, names = {}, {}
            repeat
                fields[#fields + 1] = parse_field(depth + 1, names)
            until not consume(",")
            expect("}")
            for _, field in ipairs(fields) do
                assert(field.type.kind ~= KIND.NONCE, "nonce must be a top-level field")
            end
            node = { kind = KIND.STRUCT, fields = fields }
        else
            skip()
            local token = text:match("^[a-z]+[0-9]*", pos)
            assert(token, "Expected Hyperliquid type at byte " .. pos .. " in " .. text)
            pos = pos + #token
            node = scalar(token)
        end
        while consume("[]") do
            assert(node.kind ~= KIND.NONCE, "nonce must be a top-level field")
            depth = depth + 1
            assert(depth <= 64, "Hyperliquid type exceeds maximum depth (64)")
            node = { kind = KIND.ARRAY, element = node }
        end
        return node
    end

    local field = parse_field(1, {})
    skip()
    assert(pos == #text + 1, "Unexpected input at byte " .. pos .. " in " .. text)
    assert(not (field.optional and field.type.kind == KIND.NONCE), "nonce cannot be optional")
    return field
end

-- The EIP-712 name of a user-signed field's type.
local function eip712_type(field)
    local node = field.type
    assert(not field.optional, "A user-signed field cannot be optional: " .. field.name)
    if node.kind == KIND.STRING or node.kind == KIND.DECIMAL then return "string" end
    if node.kind == KIND.UINT or node.kind == KIND.NONCE then return "uint64" end
    if node.kind == KIND.BOOL then return "bool" end
    if node.kind == KIND.HEX and node.bytes == 20 then return "address" end
    if node.kind == KIND.HEX and node.bytes == 32 then return "bytes32" end
    error("EIP-712 has no type for user-signed field " .. field.name)
end

-- Compile an action type and its fields into a value-independent
-- description. Fields have name, type and optional; structs have fields;
-- arrays have element; hex has bytes. A user-signed call also has eip712,
-- its EIP-712 type: "<primary type>(string hyperliquidChain,<fields>)".
function M.compile(action_type, fields, primary_type)
    assert(type(action_type) == "string" and action_type ~= "", "Action type must be a non-empty string")
    assert(type(fields) == "table", "Fields must be an array of strings")
    local count = 0
    for key in pairs(fields) do
        assert(type(key) == "number" and key % 1 == 0 and key >= 1, "Invalid field index")
        count = count + 1
    end

    local reserved = { type = true }
    if primary_type ~= nil then
        assert(type(primary_type) == "string" and primary_type:match("^[%w_:]+$"),
            "Primary type must be an EIP-712 type name")
        reserved.hyperliquidChain = true
        reserved.signatureChainId = true
    end
    local params, names = {}, {}
    for i = 1, count do
        assert(rawget(fields, i) ~= nil, "Sparse fields")
        local field = parse(fields[i])
        assert(not reserved[field.name], "Reserved field name: " .. field.name)
        assert(not names[field.name], "Duplicate field: " .. field.name)
        names[field.name] = true
        params[i] = field
    end

    local compiled = { prefix = action_type, params = params }
    if primary_type ~= nil then
        local members = { "string hyperliquidChain" }
        for i, field in ipairs(params) do
            members[i + 1] = eip712_type(field) .. " " .. field.name
        end
        compiled.eip712 = primary_type .. "(" .. table.concat(members, ",") .. ")"
    end
    return compiled
end

return M
