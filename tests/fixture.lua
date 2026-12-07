local Op = require('lua-lib.ops').Op
local Gas = require('lua-lib.gas').Gas
local calls = require('lua-lib.call')
local f = {
    ABI = calls.ABI,
    -- Public test vector: private scalar 1. Never use for funds.
    key = '0x' .. string.rep('0', 63) .. '1',
    owner = '0x7e5f4552091a69125d5dfcb7b8c2659029395bdf',
    to = '0x' .. string.rep('11', 20),
}

function f.send(name, data, to)
    return coroutine.yield(Op.new(name, data, to))
end

-- Supply the documented compiled Call shape. Computing selectors with
-- Call.compile needs bindings.so, which is not part of the kernel executable.
function f.call(selector, params, values)
    return setmetatable({selector = selector, params = params, values = values}, calls.Call)
end

function f.transfer()
    return f.call('\xa9\x05\x9c\xbb', {
        {kind = f.ABI.ADDRESS}, {kind = f.ABI.UINT, bits = 256},
    }, {f.owner, 42})
end

function f.gas()
    return Gas.new({gas_limit = 65000, max_priority_fee_per_gas = 3,
                    max_fee_per_gas = '0x10000000000000001'})
end

return f
