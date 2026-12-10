local M = {}

local NS = vim.api.nvim_create_namespace("sap_prompt")

---@class SapPrompt
---@field buf integer
---@field win integer
---@field augroup integer
---@field on_change fun(query: string)
---@field on_focus_tree fun()
---@field on_clear fun()
local Prompt = {}
Prompt.__index = Prompt

--- 検索プロンプトをツリーウィンドウの直上に 1 行スプリットとして開く。
---@param tree_win integer
---@param opts { initial?: string, on_change: fun(query: string), on_focus_tree: fun(), on_clear: fun() }
---@return SapPrompt
function M.open(tree_win, opts)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
	vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
	vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
	vim.api.nvim_set_option_value("filetype", "sap_prompt", { buf = buf })

	local initial = opts.initial or ""
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { initial })

	local win
	if vim.api.nvim_win_is_valid(tree_win) then
		vim.api.nvim_win_call(tree_win, function()
			vim.cmd("leftabove 1split")
			win = vim.api.nvim_get_current_win()
		end)
		vim.api.nvim_win_set_buf(win, buf)
	else
		win = vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			width = 40,
			height = 1,
			row = 1,
			col = 2,
			style = "minimal",
			border = "rounded",
		})
	end

	-- ウィンドウローカル設定のみを変更して他ウィンドウへ漏らさない。
	vim.api.nvim_set_option_value("number", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("relativenumber", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("signcolumn", "no", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("foldcolumn", "0", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("wrap", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("winfixheight", true, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("statusline", " Sap Search ", { win = win, scope = "local" })

	local augroup = vim.api.nvim_create_augroup("SapPrompt_" .. buf, { clear = true })
	local self = setmetatable({
		buf = buf,
		win = win,
		augroup = augroup,
		on_change = opts.on_change,
		on_focus_tree = opts.on_focus_tree,
		on_clear = opts.on_clear,
	}, Prompt)

	self:render_meta(nil)

	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = augroup,
		buffer = buf,
		callback = function()
			if not vim.api.nvim_buf_is_valid(buf) then
				return
			end
			local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
			-- 複数行ペースト時は単一行へ正規化し、表示と検索クエリを一致させる。
			if #lines > 1 then
				local single = table.concat(lines, " ")
				vim.api.nvim_buf_set_lines(buf, 0, -1, false, { single })
				if vim.api.nvim_win_is_valid(win) then
					pcall(vim.api.nvim_win_set_cursor, win, { 1, #single })
				end
				self.on_change(single)
				return
			end
			local query = lines[1] or ""
			self.on_change(query)
		end,
	})

	-- `:close` 等で直接閉じられた場合も空の augroup が蓄積しないよう削除する。
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = augroup,
		buffer = buf,
		once = true,
		callback = function()
			pcall(vim.api.nvim_del_augroup_by_id, augroup)
		end,
	})

	local map_opts = { buffer = buf, nowait = true, silent = true }
	-- 検索結果のツリーへ即座にフォーカス移動し、そのまま編集・選択できるようにする。
	local function focus_tree()
		vim.cmd("stopinsert")
		self.on_focus_tree()
	end
	vim.keymap.set({ "i", "n" }, "<CR>", focus_tree, map_opts)
	vim.keymap.set({ "i", "n" }, "<Tab>", focus_tree, map_opts)
	vim.keymap.set({ "i", "n" }, "<Down>", focus_tree, map_opts)
	vim.keymap.set({ "i", "n" }, "<C-j>", focus_tree, map_opts)
	vim.keymap.set("n", "<Esc>", function()
		self.on_clear()
	end, map_opts)
	vim.keymap.set("i", "<Esc>", function()
		vim.cmd("stopinsert")
		self.on_focus_tree()
	end, map_opts)
	vim.keymap.set({ "i", "n" }, "<C-c>", function()
		vim.cmd("stopinsert")
		self.on_clear()
	end, map_opts)

	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_set_current_win(win)
		vim.api.nvim_win_set_cursor(win, { 1, #initial })
		vim.cmd("startinsert!")
	end

	return self
end

--- プロンプト左端のプレフィックスと右端の件数・速度メタ情報を描画する。
---@param meta? { total: integer, matched: integer, elapsed_ms: number, indexing: boolean }
function Prompt:render_meta(meta)
	if not vim.api.nvim_buf_is_valid(self.buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(self.buf, NS, 0, -1)
	pcall(vim.api.nvim_buf_set_extmark, self.buf, NS, 0, 0, {
		virt_text = { { "/ ", "SapPromptPrefix" } },
		virt_text_pos = "inline",
		right_gravity = false,
	})
	if meta then
		local suffix = meta.indexing and " ..." or ""
		local label = string.format(" %d/%d (%.1fms)%s", meta.matched, meta.total, meta.elapsed_ms, suffix)
		pcall(vim.api.nvim_buf_set_extmark, self.buf, NS, 0, 0, {
			virt_text = { { label, "SapPromptMeta" } },
			virt_text_pos = "right_align",
		})
	end
end

function Prompt:focus()
	if vim.api.nvim_win_is_valid(self.win) then
		vim.api.nvim_set_current_win(self.win)
		local line = vim.api.nvim_buf_get_lines(self.buf, 0, 1, false)[1] or ""
		vim.api.nvim_win_set_cursor(self.win, { 1, #line })
		vim.cmd("startinsert!")
	end
end

function Prompt:close()
	pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
	if vim.api.nvim_win_is_valid(self.win) then
		vim.api.nvim_win_close(self.win, true)
	end
	if vim.api.nvim_buf_is_valid(self.buf) then
		pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
	end
end

return M
