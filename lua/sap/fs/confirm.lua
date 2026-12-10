local M = {}

local NS = vim.api.nvim_create_namespace("sap_confirm")

--- 絶対パスを root からの相対表現に短縮する。
---@param path string
---@param root_path string
---@return string
local function rel(path, root_path)
	local prefix = root_path == "/" and "/" or (root_path .. "/")
	if path:sub(1, #prefix) == prefix then
		return path:sub(#prefix + 1)
	end
	return path
end

--- 変更一覧をフロートウィンドウで確認させ、承認されたら on_confirm(true) を呼ぶ。
--- 呼び出し元がセッション終了時にキャンセルできるよう cancel 関数を返す。
---@param ops SapOp[]
---@param root_path string
---@param on_confirm fun(accepted: boolean)
---@return fun() cancel
function M.open(ops, root_path, on_confirm)
	local lines = {}
	local hls = {}

	for _, op in ipairs(ops) do
		if op.type == "create" then
			lines[#lines + 1] = string.format("  [CREATE] %s%s", rel(op.dst_path, root_path), op.is_dir and "/" or "")
			hls[#lines] = "SapPendingCreate"
		elseif op.type == "rename" then
			lines[#lines + 1] =
				string.format("  [RENAME] %s -> %s", rel(op.src_path, root_path), rel(op.dst_path, root_path))
			hls[#lines] = "SapPendingRename"
		elseif op.type == "move" then
			lines[#lines + 1] =
				string.format("  [MOVE]   %s -> %s", rel(op.src_path, root_path), rel(op.dst_path, root_path))
			hls[#lines] = "SapPendingMove"
		elseif op.type == "copy" then
			lines[#lines + 1] =
				string.format("  [COPY]   %s -> %s", rel(op.src_path, root_path), rel(op.dst_path, root_path))
			hls[#lines] = "SapPendingCopy"
		elseif op.type == "delete" then
			lines[#lines + 1] = string.format("  [DELETE] %s%s", rel(op.src_path, root_path), op.is_dir and "/" or "")
			hls[#lines] = "SapPendingDelete"
		end
	end

	lines[#lines + 1] = ""
	lines[#lines + 1] = "  [y / <CR>] Apply changes   [n / q / <Esc>] Cancel"
	hls[#lines] = "SapConfirmHint"

	local max_w = 52
	for _, l in ipairs(lines) do
		local w = vim.fn.strdisplaywidth(l) + 4
		if w > max_w then
			max_w = w
		end
	end
	local width = math.min(max_w, math.max(40, vim.o.columns - 8))
	local height = math.min(#lines, math.max(4, vim.o.lines - 8))

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
	vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

	for idx, hl in pairs(hls) do
		vim.api.nvim_buf_set_extmark(buf, NS, idx - 1, 0, {
			end_col = #lines[idx],
			hl_group = hl,
		})
	end

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2),
		col = math.floor((vim.o.columns - width) / 2),
		style = "minimal",
		border = "rounded",
		title = string.format(" Confirm %d file change(s) ", #ops),
		title_pos = "center",
	})

	local augroup = vim.api.nvim_create_augroup("SapConfirm_" .. win, { clear = true })
	local decided = false
	local function finish(accepted)
		if decided then
			return
		end
		decided = true
		pcall(vim.api.nvim_del_augroup_by_id, augroup)
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
		on_confirm(accepted)
	end

	-- `:close` 等でウィンドウを直接閉じられた場合もキャンセルを確実に通知する。
	vim.api.nvim_create_autocmd("WinClosed", {
		group = augroup,
		pattern = tostring(win),
		once = true,
		callback = function()
			vim.schedule(function()
				finish(false)
			end)
		end,
	})

	local map_opts = { buffer = buf, nowait = true, silent = true }
	vim.keymap.set("n", "y", function()
		finish(true)
	end, map_opts)
	vim.keymap.set("n", "Y", function()
		finish(true)
	end, map_opts)
	vim.keymap.set("n", "<CR>", function()
		finish(true)
	end, map_opts)
	vim.keymap.set("n", "n", function()
		finish(false)
	end, map_opts)
	vim.keymap.set("n", "q", function()
		finish(false)
	end, map_opts)
	vim.keymap.set("n", "<Esc>", function()
		finish(false)
	end, map_opts)

	return function()
		finish(false)
	end
end

return M
