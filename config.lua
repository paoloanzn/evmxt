require "dotenv".config()

local function print_error_and_exit(message)
	print(string.format("error: %s", message))
	os.exit(1)
end

local function init()
	local rpc_url = os.getenv("RPC_URL")
	if rpc_url == nil then print_error_and_exit("RPC_URL is missing") end
	-- One table per chain. A chain without an rpc_url has no node: its
	-- operations that need one fail.
	local config = {
		evm = { rpc_url = rpc_url },
		solana = { rpc_url = os.getenv("SOLANA_RPC_URL") },
	}
	return config
end

_G.global_config = init()
