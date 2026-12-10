local node_mod = require("sap.tree.node")

local M = {}

local uv = vim.uv or vim.loop

---@class SapScanEntry
---@field name string
---@field type "directory"|"file"|"link"
---@field link_target_type? "directory"|"file"

---@param dir_path string
---@param name string
---@param entry_type string|nil
---@return SapScanEntry
local function build_entry(dir_path, name, entry_type)
	local normalized_type = entry_type
	local link_target_type = nil

	if normalized_type == "link" or not normalized_type then
		local full = node_mod.join_path(dir_path, name)
		local lstat = uv.fs_lstat(full)
		if lstat and lstat.type == "link" then
			normalized_type = "link"
			-- 壊れたシンボリックリンクでもクラッシュさせず file 扱いとして表示する。
			local stat = uv.fs_stat(full)
			if stat and stat.type == "directory" then
				link_target_type = "directory"
			elseif stat then
				link_target_type = "file"
			end
		elseif lstat then
			normalized_type = lstat.type
		end
	end

	if normalized_type ~= "directory" and normalized_type ~= "link" then
		normalized_type = "file"
	end

	return {
		name = name,
		type = normalized_type,
		link_target_type = link_target_type,
	}
end

--- ディレクトリ直下のエントリ一覧を同期的にスキャンする。
---@param dir_path string
---@return SapScanEntry[]?, string?
function M.scan_dir_sync(dir_path)
	local handle, err = uv.fs_scandir(dir_path)
	if not handle then
		return nil, err
	end
	local entries = {}
	while true do
		local name, entry_type = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		entries[#entries + 1] = build_entry(dir_path, name, entry_type)
	end
	return entries, nil
end

--- ディレクトリ直下のエントリ一覧を非同期にスキャンする。
--- コールバックは UI 操作を安全に行えるよう vim.schedule 経由で呼ばれる。
---@param dir_path string
---@param callback fun(entries: SapScanEntry[]?, err: string?)
function M.scan_dir_async(dir_path, callback)
	uv.fs_scandir(dir_path, function(err, handle)
		if err or not handle then
			vim.schedule(function()
				callback(nil, err or "scandir failed")
			end)
			return
		end
		local entries = {}
		while true do
			local name, entry_type = uv.fs_scandir_next(handle)
			if not name then
				break
			end
			entries[#entries + 1] = build_entry(dir_path, name, entry_type)
		end
		vim.schedule(function()
			callback(entries, nil)
		end)
	end)
end

return M
