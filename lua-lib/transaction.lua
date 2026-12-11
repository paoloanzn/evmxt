--[[
    This module builds the Transaction object that solana.send_transaction
    takes: a list of instructions the kernel runs in order, in one Solana
    transaction that the active wallet pays for and signs.

    Each instruction names its program, the accounts it reads or writes, and
    its data. Program IDs and account keys are base58 strings, and data is a
    string of raw bytes, as string.pack builds them. Only the active wallet
    signs, so only its account can be marked as a signer. The kernel checks
    each key when the Op is sent.

    Usage: transfer 5000 lamports with the System Program:
    local Transaction = require("lua-lib.transaction").Transaction
    local transfer = Transaction.new({
        {
            program_id = "11111111111111111111111111111111",
            accounts = {
                { pubkey = wallet.address, signer = true, writable = true },
                { pubkey = recipient, signer = false, writable = true },
            },
            data = string.pack("<I4I8", 2, 5000),
        },
    })
    local signature = send_op(Op.new("solana.send_transaction", transfer))
]]--

local M = {}

---@class AccountMeta
---@field pubkey string Base58 public key.
---@field signer boolean
---@field writable boolean

---@class Instruction
---@field program_id string Base58 program ID.
---@field accounts AccountMeta[]
---@field data string Raw instruction data.

---@class Transaction
---@field instructions Instruction[]
local Transaction = {}
Transaction.__index = Transaction

---@param instructions Instruction[]
---@return Transaction
function Transaction.new(instructions)
    assert(type(instructions) == "table" and #instructions > 0,
        "a Transaction needs a list of at least one instruction")
    for i, instruction in ipairs(instructions) do
        local where = "instruction " .. i
        assert(type(instruction) == "table", where .. " must be a table")
        assert(type(instruction.program_id) == "string", where .. " program_id must be a base58 string")
        assert(type(instruction.data) == "string", where .. " data must be a string")
        assert(type(instruction.accounts) == "table", where .. " accounts must be a list")
        for j, account in ipairs(instruction.accounts) do
            local at = where .. " account " .. j
            assert(type(account) == "table", at .. " must be a table")
            assert(type(account.pubkey) == "string", at .. " pubkey must be a base58 string")
            assert(type(account.signer) == "boolean", at .. " signer must be a boolean")
            assert(type(account.writable) == "boolean", at .. " writable must be a boolean")
        end
    end
    return setmetatable({ instructions = instructions }, Transaction)
end

M.Transaction = Transaction

return M
