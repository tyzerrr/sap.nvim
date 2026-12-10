local M = {}

local uv = vim.uv or vim.loop

--- LSP サーバへ `workspace/willRenameFiles` を送信し、返却された WorkspaceEdit を適用する。
--- `orig_src_path` がある場合は移動前に実在する元パスを oldUri として渡す。
---@param moves { src_path: string, orig_src_path?: string, dst_path: string }[]
function M.will_rename(moves)
	if #moves == 0 then
		return
	end
	local files = {}
	for _, m in ipairs(moves) do
		files[#files + 1] = {
			oldUri = vim.uri_from_fname(m.orig_src_path or m.src_path),
			newUri = vim.uri_from_fname(m.dst_path),
		}
	end

	for _, client in ipairs(vim.lsp.get_clients()) do
		local supports = client.supports_method and client:supports_method("workspace/willRenameFiles")
		if supports then
			local resp = client:request_sync("workspace/willRenameFiles", { files = files }, 1000)
			if resp and resp.result then
				vim.lsp.util.apply_workspace_edit(resp.result, client.offset_encoding or "utf-16")
			end
		end
	end
end

--- LSP サーバへ `workspace/didRenameFiles` を通知する。
---@param moves { src_path: string, orig_src_path?: string, dst_path: string }[]
function M.did_rename(moves)
	if #moves == 0 then
		return
	end
	local files = {}
	for _, m in ipairs(moves) do
		files[#files + 1] = {
			oldUri = vim.uri_from_fname(m.orig_src_path or m.src_path),
			newUri = vim.uri_from_fname(m.dst_path),
		}
	end

	for _, client in ipairs(vim.lsp.get_clients()) do
		local supports = client.supports_method and client:supports_method("workspace/didRenameFiles")
		if supports then
			client:notify("workspace/didRenameFiles", { files = files })
		end
	end
end

--- リネーム・移動が完了したファイル/ディレクトリ配下の開いているバッファ名を最終パスへ追従させる。
--- スワップ（a <-> b）によるバッファ名衝突は一時名へ退避してから解決する。
---@param moves { src_path: string, orig_src_path?: string, dst_path: string, is_dir?: boolean }[]
---@return string[] errors
function M.sync_open_buffers(moves)
	local errors = {}
	if #moves == 0 then
		return errors
	end

	-- 各開中バッファに対する最終パスを算出する。
	-- 子の明示的移動があればそれを優先し、なければ最も深い移動済み親ディレクトリで置換する。
	local exact_map = {}
	local dir_moves = {}
	for _, m in ipairs(moves) do
		local old_path = m.orig_src_path or m.src_path
		exact_map[old_path] = m.dst_path
		if m.is_dir then
			dir_moves[#dir_moves + 1] = { src = old_path, dst = m.dst_path }
		end
	end
	table.sort(dir_moves, function(a, b)
		return #a.src > #b.src
	end)

	local renames = {} -- { { buf = integer, old_name = string, new_name = string } }
	local old_name_to_buf = {}
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_get_option_value("buftype", { buf = buf }) == "" then
			local bname = vim.api.nvim_buf_get_name(buf)
			if bname ~= "" then
				old_name_to_buf[bname] = buf
				local target = exact_map[bname]
				if not target then
					for _, dm in ipairs(dir_moves) do
						local prefix = dm.src .. "/"
						if bname:sub(1, #prefix) == prefix then
							target = dm.dst .. bname:sub(#dm.src + 1)
							break
						end
					end
				end
				if target and target ~= bname then
					renames[#renames + 1] = { buf = buf, old_name = bname, new_name = target }
				end
			end
		end
	end

	if #renames == 0 then
		return errors
	end

	-- スワップや連鎖衝突を避けるため、移動先が別バッファと衝突するものは一度一時名へ退避する。
	local need_stage = false
	for _, r in ipairs(renames) do
		local holder = old_name_to_buf[r.new_name]
		if holder and holder ~= r.buf then
			need_stage = true
			break
		end
	end

	if need_stage then
		local stamp = uv.hrtime() % 1000000
		for i, r in ipairs(renames) do
			local tmp_name = string.format("%s.__sap_buf_tmp_%d_%d", r.old_name, stamp, i)
			local ok, err = pcall(vim.api.nvim_buf_set_name, r.buf, tmp_name)
			if not ok then
				errors[#errors + 1] =
					string.format("バッファ一時改名失敗 (%s): %s", r.old_name, tostring(err))
			end
		end
	end

	for _, r in ipairs(renames) do
		local ok, err = pcall(vim.api.nvim_buf_set_name, r.buf, r.new_name)
		if not ok then
			errors[#errors + 1] =
				string.format("バッファ改名失敗 (%s -> %s): %s", r.old_name, r.new_name, tostring(err))
		end
	end

	return errors
end

return M
