local config = require("sap.config")

local M = {}

local NS = vim.api.nvim_create_namespace("sap_prompt")

---@class SapPrompt
---@field buf integer
---@field win integer
---@field spacer_win? integer
---@field spacer_buf? integer
---@field tree_win integer
---@field is_floating_tree boolean
---@field augroup integer
---@field closed boolean
---@field on_change fun(query: string)
---@field on_focus_tree fun()
---@field on_clear fun()
local Prompt = {}
Prompt.__index = Prompt

--- 対象ウィンドウがフローティングウィンドウかを判定する。
---@param win integer
---@return boolean
local function is_float_win(win)
	if not vim.api.nvim_win_is_valid(win) then
		return false
	end
	local cfg = vim.api.nvim_win_get_config(win)
	return cfg and cfg.relative ~= nil and cfg.relative ~= ""
end

--- 検索プロンプト用のフロートウィンドウ設定を算出する。
---@param tree_win integer
---@param spacer_win? integer
---@param floating_tree boolean
---@return table win_config
local function compute_prompt_win_config(tree_win, spacer_win, floating_tree)
	local base = {
		height = 1,
		style = "minimal",
		border = "rounded",
		title = " Search ",
		title_pos = "left",
		zindex = 60,
	}

	if floating_tree and vim.api.nvim_win_is_valid(tree_win) then
		local tcfg = vim.api.nvim_win_get_config(tree_win)
		local trow = type(tcfg.row) == "table" and tcfg.row[false] or tonumber(tcfg.row) or 3
		local tcol = type(tcfg.col) == "table" and tcfg.col[false] or tonumber(tcfg.col) or 2
		local twidth = tonumber(tcfg.width) or 40
		base.relative = "editor"
		base.width = math.max(20, twidth)
		base.row = math.max(0, trow - 3)
		base.col = tcol
		return base
	end

	if spacer_win and vim.api.nvim_win_is_valid(spacer_win) then
		local sw = vim.api.nvim_win_get_width(spacer_win)
		-- rounded border が左右 1 列ずつ使うため、スペーサー幅にピッタリ収まるよう 2 列引く。
		base.relative = "win"
		base.win = spacer_win
		base.row = 0
		base.col = 0
		base.width = math.max(12, sw - 2)
		return base
	end

	base.relative = "editor"
	base.width = 40
	base.row = 1
	base.col = 2
	return base
end

--- 検索プロンプトを枠付き入力ボックス（snacks 風）としてツリー直上に開く。
--- 通常スプリット時は 3 行スペーサーの上に丸角フロートを重ねることで、ツリー 1 行目を隠さずに枠を描画する。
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

	local floating_tree = is_float_win(tree_win)
	local spacer_win = nil
	local spacer_buf = nil

	if not floating_tree and vim.api.nvim_win_is_valid(tree_win) then
		spacer_buf = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_set_option_value("buftype", "nofile", { buf = spacer_buf })
		vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = spacer_buf })
		vim.api.nvim_set_option_value("swapfile", false, { buf = spacer_buf })
		vim.api.nvim_set_option_value("modifiable", false, { buf = spacer_buf })
		vim.api.nvim_set_option_value("filetype", "sap_prompt_spacer", { buf = spacer_buf })

		vim.api.nvim_win_call(tree_win, function()
			vim.cmd("leftabove 3split")
			spacer_win = vim.api.nvim_get_current_win()
		end)
		vim.api.nvim_win_set_buf(spacer_win, spacer_buf)
		vim.api.nvim_set_option_value("number", false, { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("relativenumber", false, { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("signcolumn", "no", { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("foldcolumn", "0", { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("winfixheight", true, { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("winfixwidth", true, { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("fillchars", "eob: ", { win = spacer_win, scope = "local" })
		vim.api.nvim_set_option_value("statusline", " ", { win = spacer_win, scope = "local" })
	end

	local win = vim.api.nvim_open_win(buf, true, compute_prompt_win_config(tree_win, spacer_win, floating_tree))

	-- ウィンドウローカル設定のみを変更して他ウィンドウへ漏らさない。
	vim.api.nvim_set_option_value("number", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("relativenumber", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("signcolumn", "no", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("foldcolumn", "0", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("wrap", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("statusline", " SAP Search %= <CR>/<Tab> tree · <C-c> clear ", {
		win = win,
		scope = "local",
	})
	vim.api.nvim_set_option_value(
		"winhighlight",
		"Normal:SapPromptNormal,FloatBorder:SapPromptBorder,FloatTitle:SapPromptTitle",
		{ win = win, scope = "local" }
	)

	local augroup = vim.api.nvim_create_augroup("SapPrompt_" .. buf, { clear = true })
	local self = setmetatable({
		buf = buf,
		win = win,
		spacer_win = spacer_win,
		spacer_buf = spacer_buf,
		tree_win = tree_win,
		is_floating_tree = floating_tree,
		augroup = augroup,
		closed = false,
		on_change = opts.on_change,
		on_focus_tree = opts.on_focus_tree,
		on_clear = opts.on_clear,
	}, Prompt)

	self:render_meta(nil)

	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = augroup,
		buffer = buf,
		callback = function()
			if self.closed or not vim.api.nvim_buf_is_valid(buf) then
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

	-- ウィンドウ幅変更時に枠付きプロンプトの幅を追従させる。
	vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
		group = augroup,
		callback = function()
			if self.closed or not vim.api.nvim_win_is_valid(self.win) then
				return
			end
			pcall(
				vim.api.nvim_win_set_config,
				self.win,
				compute_prompt_win_config(self.tree_win, self.spacer_win, self.is_floating_tree)
			)
		end,
	})

	-- スペーサーウィンドウにカーソルが移った場合は即座に検索ボックスへフォーカスを逃がす。
	if spacer_win then
		vim.api.nvim_create_autocmd("WinEnter", {
			group = augroup,
			callback = function()
				if not self.closed and vim.api.nvim_get_current_win() == spacer_win then
					if vim.api.nvim_win_is_valid(self.win) then
						vim.api.nvim_set_current_win(self.win)
					end
				end
			end,
		})
	end

	-- `:close` 等で直接閉じられた場合もスペーサーと augroup を確実に後始末し、セッション側へ通知する。
	local watch_wins = { tostring(win) }
	if spacer_win then
		watch_wins[#watch_wins + 1] = tostring(spacer_win)
	end
	vim.api.nvim_create_autocmd("WinClosed", {
		group = augroup,
		pattern = watch_wins,
		once = true,
		callback = function()
			vim.schedule(function()
				if self.closed then
					return
				end
				self:close()
				if opts.on_external_close then
					opts.on_external_close()
				end
			end)
		end,
	})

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

--- プロンプト左端のアイコンプレフィックスと右端の件数・速度メタ情報を描画する。
---@param meta? { total: integer, matched: integer, elapsed_ms: number, indexing: boolean }
function Prompt:render_meta(meta)
	if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(self.buf, NS, 0, -1)
	local prefix = config.get().view.icons and " " or "/ "
	pcall(vim.api.nvim_buf_set_extmark, self.buf, NS, 0, 0, {
		virt_text = { { prefix, "SapPromptPrefix" } },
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
	if not self.closed and vim.api.nvim_win_is_valid(self.win) then
		vim.api.nvim_set_current_win(self.win)
		local line = vim.api.nvim_buf_get_lines(self.buf, 0, 1, false)[1] or ""
		vim.api.nvim_win_set_cursor(self.win, { 1, #line })
		vim.cmd("startinsert!")
	end
end

function Prompt:close()
	if self.closed then
		return
	end
	self.closed = true
	pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
	if vim.api.nvim_win_is_valid(self.win) then
		pcall(vim.api.nvim_win_close, self.win, true)
	end
	if self.spacer_win and vim.api.nvim_win_is_valid(self.spacer_win) then
		pcall(vim.api.nvim_win_close, self.spacer_win, true)
	end
	if vim.api.nvim_buf_is_valid(self.buf) then
		pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
	end
	if self.spacer_buf and vim.api.nvim_buf_is_valid(self.spacer_buf) then
		pcall(vim.api.nvim_buf_delete, self.spacer_buf, { force = true })
	end
end

return M
