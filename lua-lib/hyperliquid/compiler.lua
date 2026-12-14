--[[
    This module handles the work behind Call.compile for Hyperliquid by
    turning an action's type, its fields and how it is signed into a
    reusable description: the type, which every action starts with, a tree
    of field descriptors, and the signed data, all of which the kernel can
    read without parsing type strings. The kernel
    (kernel/hyperliquid/lua_action.zig) writes each call's values against it
    as a MessagePack map, which the server hashes, and sends the same map as
    JSON.

    The server hashes its own copy of the action, with its fields in its own
    order, so fields must be listed in that order. Each field is
    "name: type", optionally followed by '?' when it may be left out, or,
    at the top level, by "= value" when every call sends the same value:

    field  := name ':' type ['?'] ['=' value]
    type   := (scalar | '{' field (',' field)* '}') ('[]')*
    scalar := uint | int | bool | string | decimal | address | hex<N>
            | nonce | network '(' mainnet '|' testnet ')'

    A braced list is a map of its fields; T[] is an array of T. decimal is a
    number the server reads as a string, such as a price. address is hex20:
    "0x" then N bytes in hex. The kernel fills two kinds of top-level field:
    nonce, with the action's nonce, and network, with its mainnet or its
    testnet text, as global_config.hyperliquid.testnet picks.

    A call that is sent signed names its signed data, an EIP-712 struct:

    { domain = { name = ..., version = ..., chainId = ..., verifyingContract = ... },
      type = "Name(type name,...)",
      values = { name = "network(mainnet|testnet)" | "action_hash", ... } }

    The domain may leave out any of its four fields. Each member of the type
    takes its value from `values` or else from the top-level field of the
    same name, which must not be optional. action_hash is the kernel's hash
    of the action, its nonce and its target (bytes32). A member is string,
    bytes32, address, bool, uint64 or uint256, and takes a field of the
    matching kind: string from string, decimal or network; uint from uint or
    nonce; bool from bool; address from address; bytes32 from hex32. A call
    without signed data is a read.
    https://eips.ethereum.org/EIPS/eip-712
]]--
local M = {}

-- Type tags read by kernel/hyperliquid/lua_action.zig.
local KIND = {
    UINT = 1, INT = 2, BOOL = 3, STRING = 4, DECIMAL = 5,
    HEX = 6, ARRAY = 7, STRUCT = 8, NONCE = 9, NETWORK = 10,
}
M.KIND = KIND

-- Where a signed member's value comes from, and its EIP-712 type.
local MEMBER = { FIELD = 1, VALUE = 2, NETWORK = 3, ACTION_HASH = 4 }
local EIP712 = { STRING = 1, BYTES32 = 2, ADDRESS = 3, UINT = 4, BOOL = 5 }
M.MEMBER = MEMBER
M.EIP712 = EIP712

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

-- "network(mainnet|testnet)" as a descriptor, or nil.
local function network(text)
    local mainnet, testnet = text:match("^network%(([^|()]+)|([^|()]+)%)$")
    if not mainnet then return nil end
    return { kind = KIND.NETWORK, mainnet = mainnet, testnet = testnet }
end

-- A constant's Lua value, read from its text as its field's type takes it.
local function constant(node, text, name)
    local kind = node.kind
    if kind == KIND.UINT or kind == KIND.INT then
        local value = math.tointeger(tonumber(text))
        assert(value and text:match("^%-?[0-9]+$") and (kind == KIND.INT or value >= 0),
            "Invalid constant for " .. name .. ": " .. text)
        return value
    end
    if kind == KIND.BOOL then
        assert(text == "true" or text == "false", "Invalid constant for " .. name .. ": " .. text)
        return text == "true"
    end
    assert(kind == KIND.STRING or kind == KIND.DECIMAL or kind == KIND.HEX,
        "Field " .. name .. " cannot have a constant")
    return text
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
                local kind = field.type.kind
                assert(kind ~= KIND.NONCE and kind ~= KIND.NETWORK, "nonce and network must be top-level fields")
            end
            node = { kind = KIND.STRUCT, fields = fields }
        else
            skip()
            local token = text:match("^[a-z]+[0-9]*", pos)
            assert(token, "Expected Hyperliquid type at byte " .. pos .. " in " .. text)
            pos = pos + #token
            if token == "network" then
                local close = text:find(")", pos, true)
                node = network(text:sub(pos - #token, close or #text))
                assert(node, "Expected network(mainnet|testnet) in " .. text)
                pos = close + 1
            else
                node = scalar(token)
            end
        end
        while consume("[]") do
            assert(node.kind ~= KIND.NONCE and node.kind ~= KIND.NETWORK, "nonce and network must be top-level fields")
            depth = depth + 1
            assert(depth <= 64, "Hyperliquid type exceeds maximum depth (64)")
            node = { kind = KIND.ARRAY, element = node }
        end
        return node
    end

    local field = parse_field(1, {})
    local kind = field.type.kind
    assert(not (field.optional and (kind == KIND.NONCE or kind == KIND.NETWORK)),
        field.name .. " cannot be optional")
    if consume("=") then
        assert(not field.optional, "An optional field cannot have a constant: " .. field.name)
        skip()
        local value = text:sub(pos):match("^(.-)%s*$")
        field.constant = constant(field.type, value, field.name)
        field.fixed = true
        pos = #text + 1
    end
    skip()
    assert(pos == #text + 1, "Unexpected input at byte " .. pos .. " in " .. text)
    return field
end

local domain_fields = {
    { "name", "string", EIP712.STRING }, { "version", "string", EIP712.STRING },
    { "chainId", "uint256", EIP712.UINT }, { "verifyingContract", "address", EIP712.ADDRESS },
}

-- The EIP712Domain struct: its type and its constant members.
local function compile_domain(domain)
    assert(type(domain) == "table", "Signing data needs a domain table")
    local known = {}
    for _, field in ipairs(domain_fields) do known[field[1]] = true end
    for key in pairs(domain) do assert(known[key], "Unknown domain field: " .. tostring(key)) end

    local members, parts = {}, {}
    for _, field in ipairs(domain_fields) do
        local name, eip712_name, eip712 = field[1], field[2], field[3]
        local value = domain[name]
        if value ~= nil then
            if eip712 == EIP712.STRING then
                assert(type(value) == "string", "domain." .. name .. " must be a string")
            elseif eip712 == EIP712.UINT then
                assert(math.type(value) == "integer" and value >= 0, "domain.chainId must be a non-negative integer")
            else
                assert(type(value) == "string" and #value == 42 and value:match("^0x[0-9a-fA-F]+$"),
                    "domain.verifyingContract must be a 0x address")
            end
            members[#members + 1] = { kind = MEMBER.VALUE, eip712 = eip712, value = value }
            parts[#parts + 1] = eip712_name .. " " .. name
        end
    end
    return { type = "EIP712Domain(" .. table.concat(parts, ",") .. ")", members = members }
end

-- Which field kinds each EIP-712 member type takes.
local takes = {
    string = { eip712 = EIP712.STRING, kinds = { [KIND.STRING] = true, [KIND.DECIMAL] = true, [KIND.NETWORK] = true } },
    uint64 = { eip712 = EIP712.UINT, kinds = { [KIND.UINT] = true, [KIND.NONCE] = true } },
    uint256 = { eip712 = EIP712.UINT, kinds = { [KIND.UINT] = true, [KIND.NONCE] = true } },
    bool = { eip712 = EIP712.BOOL, kinds = { [KIND.BOOL] = true } },
    address = { eip712 = EIP712.ADDRESS, hex = 20 },
    bytes32 = { eip712 = EIP712.BYTES32, hex = 32 },
}

-- The signed struct: its domain, its canonical type and where each member's
-- value comes from.
local function compile_signing(signing, params)
    assert(type(signing) == "table", "Signing data must be a table")
    for key in pairs(signing) do
        assert(key == "domain" or key == "type" or key == "values", "Unknown signing field: " .. tostring(key))
    end
    assert(type(signing.type) == "string", "Signing data needs a type such as \"Name(string a,uint64 b)\"")
    local primary, list = signing.type:match("^%s*([%w_:]+)%s*%((.*)%)%s*$")
    assert(primary, "Invalid EIP-712 type: " .. signing.type)
    local values = signing.values or {}
    assert(type(values) == "table", "Signing values must be a table")

    local fields = {}
    for i, field in ipairs(params) do fields[field.name] = i end
    local members, parts, used = {}, {}, {}
    for member in list:gmatch("[^,]+") do
        local member_type, name = member:match("^%s*([%w]+)%s+([%a_][%w_]*)%s*$")
        assert(member_type, "Invalid EIP-712 member: " .. member)
        assert(not used[name], "Duplicate EIP-712 member: " .. name)
        used[name] = true
        local rule = takes[member_type]
        assert(rule, "Unsupported EIP-712 type: " .. member_type)
        parts[#parts + 1] = member_type .. " " .. name

        local source = values[name]
        if source ~= nil then
            assert(type(source) == "string", "Signing value for " .. name .. " must be a string")
            if source == "action_hash" then
                assert(rule.eip712 == EIP712.BYTES32, "action_hash is bytes32: " .. name)
                members[#members + 1] = { kind = MEMBER.ACTION_HASH, eip712 = EIP712.BYTES32 }
            else
                local node = network(source)
                assert(node, "Signing value for " .. name .. " must be action_hash or network(mainnet|testnet)")
                assert(rule.eip712 == EIP712.STRING, "A network value is a string: " .. name)
                members[#members + 1] = { kind = MEMBER.NETWORK, eip712 = EIP712.STRING,
                    mainnet = node.mainnet, testnet = node.testnet }
            end
        else
            local i = fields[name]
            assert(i, "No field for EIP-712 member " .. name)
            local field = params[i]
            assert(not field.optional, "EIP-712 member " .. name .. " cannot be an optional field")
            local node = field.type
            local fits = rule.kinds and rule.kinds[node.kind]
                or (rule.hex and node.kind == KIND.HEX and node.bytes == rule.hex)
            assert(fits, "Field " .. name .. " does not fit EIP-712 type " .. member_type)
            members[#members + 1] = { kind = MEMBER.FIELD, eip712 = rule.eip712, field = i }
        end
    end
    for name in pairs(values) do assert(used[name], "Signing value for unknown member: " .. tostring(name)) end
    assert(#members > 0, "An EIP-712 type needs at least one member")

    return {
        domain = compile_domain(signing.domain),
        type = primary .. "(" .. table.concat(parts, ",") .. ")",
        members = members,
    }
end

-- Compile an action type, its fields and its signing data into a
-- value-independent description. Fields have name, type, optional, and
-- fixed and constant for a constant; structs have fields; arrays have
-- element; hex has bytes; network has mainnet and testnet. A signed call
-- also has signature: its domain (type and members), type and members.
function M.compile(action_type, fields, signing)
    assert(type(action_type) == "string" and action_type ~= "", "Action type must be a non-empty string")
    assert(type(fields) == "table", "Fields must be an array of strings")
    local count = 0
    for key in pairs(fields) do
        assert(type(key) == "number" and key % 1 == 0 and key >= 1, "Invalid field index")
        count = count + 1
    end

    local params, names = {}, {}
    for i = 1, count do
        assert(rawget(fields, i) ~= nil, "Sparse fields")
        local field = parse(fields[i])
        assert(field.name ~= "type", "Reserved field name: type")
        assert(not names[field.name], "Duplicate field: " .. field.name)
        names[field.name] = true
        params[i] = field
    end

    local compiled = { prefix = action_type, params = params }
    if signing ~= nil then
        compiled.signature = compile_signing(signing, params)
    else
        for _, field in ipairs(params) do
            assert(field.type.kind ~= KIND.NONCE, "A nonce needs signing data: " .. field.name)
        end
    end
    return compiled
end

return M
