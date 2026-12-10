local config = require("sap.config")
local backend_lua = require("sap.search.backend_lua")

local M = {}

--- 設定に応じた検索バックエンドを生成する（Phase 2 で Rust バックエンドへ差し替え可能な境界）。
---@param root_path string
---@return SapLuaSearchBackend
function M.create(root_path)
	local cfg = config.get().search
	if cfg.backend == "auto" then
		local ok, rust_mod = pcall(require, "sap.search.backend_rust")
		if ok and rust_mod and type(rust_mod.is_available) == "function" and rust_mod.is_available() then
			return rust_mod.new(root_path)
		end
	end
	return backend_lua.new(root_path)
end

return M
