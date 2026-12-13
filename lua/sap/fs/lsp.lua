local node_mod = require("sap.tree.node")

local M = {}

local uv = vim.uv or vim.loop

--- バッファを表示している全ウィンドウのビュー（カーソル・スクロール位置）を退避する。
---@param buf integer
---@return { win: integer, view: table }[]
local function save_buf_views(buf)
	local views = {}
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
			local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
			if ok and view then
				views[#views + 1] = { win = win, view = view }
			end
		end
	end
	return views
end

--- 退避したウィンドウビューを復元する。
---@param views { win: integer, view: table }[]
local function restore_buf_views(views)
	for _, item in ipairs(views) do
		if vim.api.nvim_win_is_valid(item.win) then
			pcall(vim.api.nvim_win_call, item.win, function()
				vim.fn.winrestview(item.view)
			end)
		end
	end
end

--- `nvim_buf_set_name` 後に残る Neovim 内部の `BF_NOTEDITED` フラグを解消し、
--- リネーム後のバッファに対する次回 `:w` が `E13: File exists` で失敗しないようにする。
---@param buf integer
---@param new_name string
local function refresh_renamed_buffer_state(buf, new_name)
	if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
		return
	end
	if not uv.fs_stat(new_name) then
		return
	end

	local views = save_buf_views(buf)
	local was_modified = vim.api.nvim_get_option_value("modified", { buf = buf })
	if was_modified then
		-- 未保存の変更がある場合はディスクへ早期書き出しも破棄もせず、
		-- `noautocmd edit!` で BF_NOTEDITED だけを落としてから編集内容と modified 状態を復元する。
		local saved_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		pcall(vim.api.nvim_buf_call, buf, function()
			vim.cmd("silent! keepalt noautocmd edit!")
		end)
		if vim.api.nvim_buf_is_valid(buf) then
			pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, saved_lines)
			pcall(vim.api.nvim_set_option_value, "modified", true, { buf = buf })
		end
	else
		pcall(vim.api.nvim_buf_call, buf, function()
			vim.cmd("silent! keepalt edit")
		end)
	end
	restore_buf_views(views)
end

--- バッファがいずれかのウィンドウに表示されているかを返す。
---@param buf integer
---@return boolean
local function is_buf_visible(buf)
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
			return true
		end
	end
	return false
end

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
		local old_path = node_mod.normalize_path(m.orig_src_path or m.src_path)
		local dst_path = node_mod.normalize_path(m.dst_path)
		exact_map[old_path] = dst_path
		if m.is_dir then
			dir_moves[#dir_moves + 1] = { src = old_path, dst = dst_path }
		end
	end
	table.sort(dir_moves, function(a, b)
		return #a.src > #b.src
	end)

	local renames = {} -- { { buf = integer, old_name = string, new_name = string } }
	local renaming_bufs = {}
	local name_to_buf = {}
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_get_option_value("buftype", { buf = buf }) == "" then
			local raw_name = vim.api.nvim_buf_get_name(buf)
			if raw_name ~= "" then
				local bname = node_mod.normalize_path(raw_name)
				name_to_buf[bname] = buf
				if vim.api.nvim_buf_is_loaded(buf) then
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
						renaming_bufs[buf] = true
					end
				end
			end
		end
	end

	if #renames == 0 then
		return errors
	end

	-- 移動先に同名バッファが存在する場合の処理:
	-- 1) 今回のリネーム対象外かつ未変更・非表示の古いバッファなら安全に破棄して E95 を防ぐ
	-- 2) 今回のリネーム対象同士の衝突（スワップ・連鎖）なら一時名へ退避して解決する
	local need_stage = false
	for _, r in ipairs(renames) do
		local holder = name_to_buf[r.new_name]
		if holder and holder ~= r.buf and vim.api.nvim_buf_is_valid(holder) then
			if renaming_bufs[holder] then
				need_stage = true
			else
				local holder_loaded = vim.api.nvim_buf_is_loaded(holder)
				local holder_modified = holder_loaded and vim.api.nvim_get_option_value("modified", { buf = holder })
				if not holder_modified and not is_buf_visible(holder) then
					if pcall(vim.api.nvim_buf_delete, holder, { force = true }) then
						name_to_buf[r.new_name] = nil
					end
				end
			end
		end
	end

	local staged = {}
	if need_stage then
		local stamp = uv.hrtime() % 1000000
		for i, r in ipairs(renames) do
			local tmp_name = string.format("%s.__sap_buf_tmp_%d_%d", r.old_name, stamp, i)
			local ok, err = pcall(vim.api.nvim_buf_set_name, r.buf, tmp_name)
			if ok then
				staged[r.buf] = true
			else
				errors[#errors + 1] =
					string.format("バッファ一時改名失敗 (%s): %s", r.old_name, tostring(err))
			end
		end
	end

	for _, r in ipairs(renames) do
		local ok, err = pcall(vim.api.nvim_buf_set_name, r.buf, r.new_name)
		if ok then
			refresh_renamed_buffer_state(r.buf, r.new_name)
		else
			-- 一時名へ退避していた場合は必ず元のバッファ名へ戻し、.__sap_buf_tmp_* を残さない。
			if staged[r.buf] then
				pcall(vim.api.nvim_buf_set_name, r.buf, r.old_name)
			end
			errors[#errors + 1] =
				string.format("バッファ改名失敗 (%s -> %s): %s", r.old_name, r.new_name, tostring(err))
		end
	end

	return errors
end

return M
