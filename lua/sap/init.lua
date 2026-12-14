local config = require("sap.config")
local state = require("sap.state")
local highlights = require("sap.status.highlights")

local M = {}

---@param opts? table
---@return SapConfig
function M.setup(opts)
	local cfg = config.setup(opts)
	highlights.setup()
	return cfg
end

---@param opts? { path?: string, kind?: "sidebar"|"float"|"replace", position?: "left"|"right", reveal?: string|boolean }
---@return SapSession?
function M.open(opts)
	return state.open(opts)
end

---@param opts? { path?: string, kind?: "sidebar"|"float"|"replace", position?: "left"|"right", reveal?: string|boolean }
---@return SapSession?
function M.toggle(opts)
	return state.toggle(opts)
end

---@param filepath? string
---@return SapSession?
function M.reveal(filepath)
	return state.reveal(filepath)
end

function M.close()
	state.close()
end

---@return SapSession?
function M.current()
	return state.current()
end

return M
