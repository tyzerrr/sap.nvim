local config = require("sap.config")
local node_mod = require("sap.tree.node")
local scanner = require("sap.tree.scanner")
local watcher_mod = require("sap.tree.watcher")
local render = require("sap.buffer.render")
local diff = require("sap.buffer.diff")
local executor = require("sap.fs.executor")
local confirm = require("sap.fs.confirm")
local search_mod = require("sap.search")
local prompt_mod = require("sap.search.prompt")
local git_mod = require("sap.status.git")
local highlights = require("sap.status.highlights")

local M = {}

local uv = vim.uv or vim.loop

---@class SapSession
---@field id integer
---@field root_path string
---@field kind "sidebar"|"float"|"replace"
---@field position "left"|"right"
---@field buf integer
---@field win integer
---@field prev_win? integer
---@field prev_buf? integer
---@field tree SapTree
---@field rows SapRow[]
---@field rows_by_id table<integer, SapRow>
---@field snapshot SapSnapshot
---@field show_hidden boolean
---@field search_query string
---@field search_matches? SapSearchMatch[]
---@field search_backend SapLuaSearchBackend
---@field prompt? SapPrompt
---@field git_tracker SapGitTracker
---@field git_status table<string, string>
---@field buf_modified table<string, boolean>
---@field pending_diff? SapDiffResult
---@field watcher? SapWatcher
---@field augroup integer
---@field diff_timer? uv.uv_timer_t
---@field cancel_confirm? fun()
---@field reload_gen integer
---@field dirty_fs boolean
---@field rendering boolean
---@field closed boolean
local Session = {}
Session.__index = Session

local next_session_id = 1
---@type SapSession?
local active_session = nil

--- statusline へ埋め込む外部由来テキスト内の `%` をエスケープし、式インジェクションを防ぐ。
---@param s string
---@return string
local function escape_statusline(s)
	return (s:gsub("%%", "%%%%"))
end

--- 未保存の新規ファイルも含め、存在する最深の祖先を realpath で正規化したパスを返す。
---@param path string
---@return string
local function resolve_path_realpath(path)
	local real = uv.fs_realpath(path)
	if real then
		return node_mod.normalize_path(real)
	end
	local norm = node_mod.normalize_path(path)
	local tail_parts = {}
	local cur = norm
	while cur ~= "" and cur ~= "/" do
		local parent = vim.fn.fnamemodify(cur, ":h")
		if parent == cur then
			break
		end
		table.insert(tail_parts, 1, vim.fn.fnamemodify(cur, ":t"))
		local real_parent = uv.fs_realpath(parent)
		if real_parent then
			return node_mod.normalize_path(node_mod.join_path(real_parent, table.concat(tail_parts, "/")))
		end
		cur = parent
	end
	return norm
end

--- root 配下なら root からの相対パスを返す。
---@param path string
---@param root string
---@return string?
local function relative_to_root(path, root)
	local prefix = root == "/" and "/" or (root .. "/")
	if path:sub(1, #prefix) ~= prefix or #path <= #prefix then
		return nil
	end
	return path:sub(#prefix + 1)
end

--- 通常ファイルバッファの絶対パスを返す（無名・特殊バッファは nil）。
--- symlink 経由で開かれた位置をツリー上で再現できるよう、ここでは実体パスへ解決しない。
---@param buf integer?
---@return string?
local function get_buf_filepath(buf)
	if not buf or not vim.api.nvim_buf_is_valid(buf) then
		return nil
	end
	if vim.api.nvim_get_option_value("buftype", { buf = buf }) ~= "" then
		return nil
	end
	local name = vim.api.nvim_buf_get_name(buf)
	if name == "" then
		return nil
	end
	return node_mod.normalize_path(vim.fn.fnamemodify(name, ":p"))
end

---@param win integer
---@return boolean
local function is_float_win(win)
	local wcfg = vim.api.nvim_win_get_config(win)
	return wcfg ~= nil and wcfg.relative ~= nil and wcfg.relative ~= ""
end

--- 開く/reveal 時にフォーカスすべきファイルを、カレントタブの窓から決める。
--- agent-review のツリー窓・BASE 窓のようなファイルでない窓から呼ばれても、
--- 同じタブで編集中のファイルへフォーカスできるよう直前の窓 → タブ内の窓の順に探す。
---@return string?
local function find_current_filepath()
	local cur_win = vim.api.nvim_get_current_win()
	local cur_buf = vim.api.nvim_win_get_buf(cur_win)
	-- sap 自身（ツリー・検索プロンプト）から呼ばれた場合に別窓のファイルへカーソルを奪われないようにする。
	if vim.startswith(vim.api.nvim_get_option_value("filetype", { buf = cur_buf }), "sap") then
		return nil
	end
	local path = get_buf_filepath(cur_buf)
	if path then
		return path
	end

	local candidates = {}
	local alt_win = vim.fn.win_getid(vim.fn.winnr("#"))
	if alt_win ~= 0 then
		candidates[#candidates + 1] = alt_win
	end
	vim.list_extend(candidates, vim.api.nvim_tabpage_list_wins(0))
	for _, win in ipairs(candidates) do
		if win ~= cur_win and not is_float_win(win) then
			local p = get_buf_filepath(vim.api.nvim_win_get_buf(win))
			if p then
				return p
			end
		end
	end
	return nil
end

--- Neovim 上で開かれている通常バッファのうち &modified=true の絶対パス集合を収集する。
---@return table<string, boolean>
local function collect_modified_buffers()
	local map = {}
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_get_option_value("buftype", { buf = b }) == "" then
			if vim.api.nvim_get_option_value("modified", { buf = b }) then
				local name = vim.api.nvim_buf_get_name(b)
				if name ~= "" then
					local real = uv.fs_realpath(name) or name
					map[node_mod.normalize_path(real)] = true
				end
			end
		end
	end
	return map
end

--- 指定ウィンドウの種別（sidebar / float / replace）でウィンドウを開く。
---@param buf integer
---@param kind "sidebar"|"float"|"replace"
---@param root_path string
---@param position "left"|"right"
---@return integer win
local function open_window(buf, kind, root_path, position)
	local cfg = config.get().view
	local win
	if kind == "float" then
		local width = math.max(36, math.floor(vim.o.columns * (cfg.float.width or 0.7)))
		local height = math.max(12, math.floor(vim.o.lines * (cfg.float.height or 0.75)))
		win = vim.api.nvim_open_win(buf, true, {
			relative = "editor",
			width = width,
			height = height,
			row = math.floor((vim.o.lines - height) / 2),
			col = math.floor((vim.o.columns - width) / 2),
			style = "minimal",
			border = cfg.float.border or "rounded",
			title = " sap: " .. vim.fn.fnamemodify(root_path, ":~") .. " ",
			title_pos = "left",
		})
	elseif kind == "replace" then
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, buf)
	else
		local cmd = position == "right" and ("botright " .. cfg.width .. "vsplit")
			or ("topleft " .. cfg.width .. "vsplit")
		vim.cmd(cmd)
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, buf)
		vim.api.nvim_set_option_value("winfixwidth", true, { win = win, scope = "local" })
	end

	-- ウィンドウローカルオプションのみを設定して他ウィンドウへ影響させない。
	vim.api.nvim_set_option_value("number", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("relativenumber", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("signcolumn", "no", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("foldcolumn", "0", { win = win, scope = "local" })
	vim.api.nvim_set_option_value("wrap", false, { win = win, scope = "local" })
	vim.api.nvim_set_option_value("cursorline", true, { win = win, scope = "local" })
	return win
end

--- 展開中ディレクトリのパス一覧を収集する（FS Watcher 同期用）。
---@param tree SapTree
---@return string[]
local function collect_expanded_dirs(tree)
	local dirs = { tree.root_path }
	local function walk(node)
		if not node.children then
			return
		end
		for _, child in ipairs(node.children) do
			if node_mod.is_dir(child) and child.expanded then
				dirs[#dirs + 1] = child.path
				walk(child)
			end
		end
	end
	walk(tree.root)
	return dirs
end

--- バッファ上の未保存操作があるかを返す。
---@return boolean
function Session:has_pending_changes()
	if not vim.api.nvim_buf_is_valid(self.buf) then
		return false
	end
	if self.pending_diff and #self.pending_diff.ops > 0 then
		return true
	end
	return vim.api.nvim_get_option_value("modified", { buf = self.buf })
end

--- ステータスラインへ現在のモードと Pending 件数を反映する。
function Session:update_statusline()
	if not vim.api.nvim_win_is_valid(self.win) then
		return
	end
	local short_root = vim.fn.fnamemodify(self.root_path, ":t")
	if short_root == "" then
		short_root = self.root_path
	end

	local parts = { " SAP ", escape_statusline(short_root) }
	if self.search_query ~= "" then
		parts[#parts + 1] = string.format("[/%s]", escape_statusline(self.search_query))
	end

	if self.pending_diff and #self.pending_diff.ops > 0 then
		local c, m, d = 0, 0, 0
		for _, op in ipairs(self.pending_diff.ops) do
			if op.type == "create" or op.type == "copy" then
				c = c + 1
			elseif op.type == "delete" then
				d = d + 1
			else
				m = m + 1
			end
		end
		parts[#parts + 1] = string.format("[+%d ~%d -%d]", c, m, d)
	end

	local sl = table.concat(parts, " ") .. " %= :w save · / search · g? help "
	vim.api.nvim_set_option_value("statusline", sl, { win = self.win, scope = "local" })
end

--- 現在のツリーまたは検索結果からバッファを再描画し、スナップショットを更新する。
---@param opts? { clear_undo?: boolean, keep_cursor_path?: string }
function Session:redraw(opts)
	if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
		return
	end

	local keep_path = opts and opts.keep_cursor_path
	if not keep_path and vim.api.nvim_win_is_valid(self.win) then
		local node = self:node_at_cursor()
		keep_path = node and node.path or nil
	end

	local is_filtered = self.search_query ~= ""
	local rows
	if is_filtered then
		rows = self.tree:build_filtered_rows(self.search_matches or {})
	else
		rows = self.tree:visible_rows({ show_hidden = self.show_hidden })
	end

	self.rows = rows
	self.rows_by_id = {}
	local visible_ids = {}
	for _, r in ipairs(rows) do
		self.rows_by_id[r.node.id] = r
		visible_ids[r.node.id] = true
	end

	self.snapshot = {
		root_path = self.root_path,
		visible_ids = visible_ids,
		nodes_by_id = vim.tbl_extend("force", {}, self.tree.by_id),
	}
	self.pending_diff = nil

	self.rendering = true
	-- スナップショットと undo 履歴の不整合（展開後に u を押すと配下全削除になる事故）を防ぐため、
	-- 明示的に clear_undo = false とされない限り再描画時に undo 履歴を初期化する。
	render.write_lines(self.buf, rows, { clear_undo = not opts or opts.clear_undo ~= false })
	self.rendering = false

	self:refresh_decorations()
	self:update_statusline()

	if self.watcher then
		self.watcher:sync(collect_expanded_dirs(self.tree))
	end

	-- カーソルを元のファイル行へ復元し、ファイル名先頭に合わせる。
	if vim.api.nvim_win_is_valid(self.win) and #rows > 0 then
		local target_lnum = 1
		if keep_path then
			for i, r in ipairs(rows) do
				if r.node.path == keep_path then
					target_lnum = i
					break
				end
			end
		end
		local line = vim.api.nvim_buf_get_lines(self.buf, target_lnum - 1, target_lnum, false)[1] or ""
		local _, _, name_col = render.parse_line_layout(line)
		pcall(vim.api.nvim_win_set_cursor, self.win, { target_lnum, name_col })
	end
end

--- バッファ実テキストを変更せず、extmark（罫線・アイコン・3層ハイライト）だけを再適用する。
function Session:refresh_decorations()
	if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
		return
	end
	render.apply_decorations(self.buf, {
		rows = self.rows,
		rows_by_id = self.rows_by_id,
		pending_by_line = self.pending_diff and self.pending_diff.pending_by_line or nil,
		git_status = self.git_status,
		buf_modified = self.buf_modified,
		tree = self.tree,
		is_filtered = self.search_query ~= "",
	})
end

--- 編集中の差分をデバウンス計算し、リアルタイムで Pending ハイライトを更新する。
function Session:schedule_pending_diff()
	if self.closed or self.rendering then
		return
	end
	if not self.diff_timer then
		self.diff_timer = uv.new_timer()
	end
	self.diff_timer:stop()
	self.diff_timer:start(50, 0, function()
		vim.schedule(function()
			if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
				return
			end
			local lines = vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)
			self.pending_diff = diff.compute(self.snapshot, lines, config.get().view.indent_width)
			-- 手動で元の名前へ戻すなどして実質差分・エラーが 0 になった場合は modified も下ろす。
			if #self.pending_diff.ops == 0 and #self.pending_diff.errors == 0 then
				vim.api.nvim_set_option_value("modified", false, { buf = self.buf })
			end
			self:refresh_decorations()
			self:update_statusline()

			-- 編集中に保留されていた外部 FS 変更があれば、undo 等で編集が解消された時点で反映する。
			if self.dirty_fs and #self.pending_diff.ops == 0 and #self.pending_diff.errors == 0 then
				self.dirty_fs = false
				self.search_backend:invalidate()
				self:reload_all({ force = true })
			end
		end)
	end)
end

--- カーソル行に対応するノードを返す（新規未保存行の場合は nil）。
---@return SapNode?
function Session:node_at_cursor()
	if not vim.api.nvim_win_is_valid(self.win) or not vim.api.nvim_buf_is_valid(self.buf) then
		return nil
	end
	local lnum = vim.api.nvim_win_get_cursor(self.win)[1]
	local line = vim.api.nvim_buf_get_lines(self.buf, lnum - 1, lnum, false)[1]
	if not line then
		return nil
	end
	local _, id = render.parse_line_layout(line)
	if id and self.tree.by_id[id] then
		return self.tree.by_id[id]
	end
	return nil
end

--- ディレクトリの展開・折りたたみを切り替える。
---@param node SapNode
function Session:toggle_dir(node)
	if not node_mod.is_dir(node) then
		return
	end
	if self:has_pending_changes() then
		vim.notify(
			"sap.nvim: 未保存の変更があります。先に :w で確定するか u で取り消してください",
			vim.log.levels.WARN
		)
		return
	end
	if node.expanded then
		node.expanded = false
		self:redraw({ keep_cursor_path = node.path })
		return
	end

	node.expanded = true
	if node.loaded then
		self:redraw({ keep_cursor_path = node.path })
	else
		local target_tree = self.tree
		local target_path = node.path
		scanner.scan_dir_async(target_path, function(entries, err)
			-- スキャン中にセッション終了・ルート切替が起きた場合は古い結果を捨てる。
			if self.closed or self.tree ~= target_tree or target_tree.by_path[target_path] ~= node then
				return
			end
			if err or not entries then
				node.expanded = false
				vim.notify("sap.nvim: ディレクトリ読み込み失敗: " .. tostring(err), vim.log.levels.ERROR)
				return
			end
			target_tree:set_children(node, entries)
			-- スキャン中にユーザーが編集を始めていたら再描画を保留して編集内容を守る。
			if self:has_pending_changes() then
				self.dirty_fs = true
				return
			end
			self:redraw({ keep_cursor_path = target_path })
		end)
	end
end

--- ファイルを開く（サイドバー時は元の編集ウィンドウで開く）。
---@param node SapNode
---@param split_cmd? "split"|"vsplit"
function Session:open_file(node, split_cmd)
	local target_path = node.path
	if self.kind == "float" or self.kind == "replace" then
		if self:has_pending_changes() then
			vim.notify(
				"sap.nvim: 未保存のツリー編集があります。先に :w で確定するか u で取り消してください",
				vim.log.levels.WARN
			)
			return
		end
	end

	if self.kind == "float" then
		self:close()
		if split_cmd then
			vim.cmd(split_cmd .. " " .. vim.fn.fnameescape(target_path))
		else
			vim.cmd("edit " .. vim.fn.fnameescape(target_path))
		end
		return
	end

	if self.kind == "replace" then
		local win = self.win
		self:close({ keep_window = true, skip_restore_buf = true })
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_set_current_win(win)
		end
		if split_cmd then
			vim.cmd(split_cmd .. " " .. vim.fn.fnameescape(target_path))
		else
			vim.cmd("edit " .. vim.fn.fnameescape(target_path))
		end
		return
	end

	-- sidebar: 同一タブの通常編集ウィンドウ（フロート・sap 系を除外）があればそこへ移動、なければ反対側へスプリット
	local cur_tab = vim.api.nvim_win_get_tabpage(self.win)
	local function is_valid_edit_win(w)
		if not w or w == self.win or not vim.api.nvim_win_is_valid(w) then
			return false
		end
		if vim.api.nvim_win_get_tabpage(w) ~= cur_tab then
			return false
		end
		local wcfg = vim.api.nvim_win_get_config(w)
		if wcfg and wcfg.relative and wcfg.relative ~= "" then
			return false
		end
		local b = vim.api.nvim_win_get_buf(w)
		local ft = vim.api.nvim_get_option_value("filetype", { buf = b })
		return ft ~= "sap" and ft ~= "sap_prompt" and ft ~= "sap_prompt_spacer"
	end

	local target_win = is_valid_edit_win(self.prev_win) and self.prev_win or nil
	if not target_win then
		for _, w in ipairs(vim.api.nvim_tabpage_list_wins(cur_tab)) do
			if is_valid_edit_win(w) then
				target_win = w
				break
			end
		end
	end

	if target_win and vim.api.nvim_win_is_valid(target_win) then
		vim.api.nvim_set_current_win(target_win)
		if split_cmd then
			vim.cmd(split_cmd .. " " .. vim.fn.fnameescape(target_path))
		else
			vim.cmd("edit " .. vim.fn.fnameescape(target_path))
		end
	else
		local fallback_split = self.position == "right" and "leftabove vsplit " or "rightbelow vsplit "
		vim.cmd(fallback_split .. vim.fn.fnameescape(target_path))
	end
end

--- `:w` でバッファ上の変更を実ファイルシステムへ安全に反映する。
function Session:save()
	if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)
	local result = diff.compute(self.snapshot, lines, config.get().view.indent_width)

	if #result.errors > 0 then
		vim.notify("sap.nvim 検証エラー:\n" .. table.concat(result.errors, "\n"), vim.log.levels.ERROR)
		return
	end

	if #result.ops == 0 then
		vim.api.nvim_set_option_value("modified", false, { buf = self.buf })
		self.pending_diff = nil
		if self.dirty_fs then
			self.dirty_fs = false
			self.search_backend:invalidate()
			self:reload_all({ force = true })
			return
		end
		self:refresh_decorations()
		self:update_statusline()
		return
	end

	local function remap_expanded_paths(ops)
		local dir_moves = {}
		for _, op in ipairs(ops) do
			if (op.type == "rename" or op.type == "move") and op.is_dir and op.orig_src_path and op.dst_path then
				dir_moves[#dir_moves + 1] = { src = op.orig_src_path, dst = op.dst_path }
			end
		end
		if #dir_moves == 0 then
			return nil
		end
		table.sort(dir_moves, function(a, b)
			return #a.src > #b.src
		end)
		local remapped = {}
		for _, p in ipairs(collect_expanded_dirs(self.tree)) do
			if p ~= self.root_path then
				for _, dm in ipairs(dir_moves) do
					if p == dm.src then
						remapped[dm.dst] = true
						break
					elseif p:sub(1, #dm.src + 1) == dm.src .. "/" then
						remapped[dm.dst .. p:sub(#dm.src + 1)] = true
						break
					end
				end
			end
		end
		return next(remapped) ~= nil and remapped or nil
	end

	local function run_execute()
		if self.closed then
			return
		end
		local expand_after = remap_expanded_paths(result.ops)
		local ok, errs = executor.execute(result.ops)
		if not ok then
			vim.notify("sap.nvim 実行エラー:\n" .. table.concat(errs, "\n"), vim.log.levels.ERROR)
		end
		-- :wq / :x / :wa が BufWriteCmd 終了直後に modified を参照するため、同期的に解除しておく。
		if vim.api.nvim_buf_is_valid(self.buf) then
			vim.api.nvim_set_option_value("modified", false, { buf = self.buf })
		end
		self.pending_diff = nil
		self.dirty_fs = false
		self.search_backend:invalidate()
		self:reload_all({ force = true, expand_paths = expand_after })
	end

	local confirm_mode = config.get().fs.confirm
	local need_confirm = confirm_mode == "always"
		or (confirm_mode == "destructive" and executor.has_destructive_ops(result.ops))

	if need_confirm then
		if self.cancel_confirm then
			self.cancel_confirm()
			self.cancel_confirm = nil
		end
		self.cancel_confirm = confirm.open(result.ops, self.root_path, function(accepted)
			self.cancel_confirm = nil
			if accepted and not self.closed then
				run_execute()
			end
		end)
	else
		run_execute()
	end
end

--- 展開中の全ディレクトリ・Git ステータス・検索結果を再読み込みする。
---@param opts? { force?: boolean, expand_paths?: table<string, boolean> }
function Session:reload_all(opts)
	if self.closed then
		return
	end
	local force = opts and opts.force or false
	local expand_paths = opts and opts.expand_paths or nil
	local target_tree = self.tree
	self.reload_gen = self.reload_gen + 1
	local my_gen = self.reload_gen

	local expanded_paths = collect_expanded_dirs(target_tree)
	local pending = #expanded_paths
	if pending == 0 then
		return
	end

	local function on_one_done()
		pending = pending - 1
		if pending > 0 or self.closed or self.tree ~= target_tree or my_gen ~= self.reload_gen then
			return
		end
		if not force and self:has_pending_changes() then
			self.dirty_fs = true
			return
		end
		if self.search_query ~= "" then
			local target_query = self.search_query
			self.search_backend:query(target_query, function(matches, meta)
				if self.closed or self.tree ~= target_tree or self.search_query ~= target_query then
					return
				end
				if not force and self:has_pending_changes() then
					self.dirty_fs = true
					return
				end
				self.search_matches = matches
				if self.prompt then
					self.prompt:render_meta(meta)
				end
				self:redraw({ clear_undo = true })
			end)
		else
			self:redraw({ clear_undo = true })
		end
	end

	local scanned = {}
	local function scan_dir_node(dir_path, dir_node)
		scanned[dir_path] = true
		scanner.scan_dir_async(dir_path, function(entries)
			if
				not self.closed
				and self.tree == target_tree
				and my_gen == self.reload_gen
				and target_tree.by_path[dir_path] == dir_node
				and entries
			then
				target_tree:set_children(dir_node, entries)
				-- リネームされた展開中ディレクトリがあれば、新パス側のノードを再展開してスキャンする。
				if expand_paths and dir_node.children then
					for _, child in ipairs(dir_node.children) do
						if node_mod.is_dir(child) and expand_paths[child.path] and not scanned[child.path] then
							child.expanded = true
							pending = pending + 1
							scan_dir_node(child.path, child)
						end
					end
				end
			end
			on_one_done()
		end)
	end

	for _, dir_path in ipairs(expanded_paths) do
		local dir_node = target_tree.by_path[dir_path]
		if dir_node then
			scan_dir_node(dir_path, dir_node)
		else
			on_one_done()
		end
	end

	self:refresh_git()
end

--- 非同期で Git ステータスを更新し、装飾へ反映する。
function Session:refresh_git()
	if self.closed or not config.get().status.git then
		return
	end
	local target_tree = self.tree
	self.git_tracker:refresh(function(status_map)
		if self.closed or self.tree ~= target_tree then
			return
		end
		self.git_status = status_map
		self:refresh_decorations()
	end)
end

--- ライブ検索プロンプトを開く（または再フォーカスする）。
function Session:open_search()
	if self.closed then
		return
	end
	if self:has_pending_changes() then
		vim.notify(
			"sap.nvim: 検索前に未保存の変更を :w または u で確定してください",
			vim.log.levels.WARN
		)
		return
	end
	if self.prompt and not self.prompt.closed and vim.api.nvim_win_is_valid(self.prompt.win) then
		self.prompt:focus()
		return
	end

	self.search_backend:ensure_index()
	self.prompt = prompt_mod.open(self.win, {
		initial = self.search_query,
		on_change = function(query)
			if self.closed then
				return
			end
			self.search_query = vim.trim(query)
			if self.search_query == "" then
				self.search_matches = nil
				-- インデックス作成中の遅延コールバックが古いクエリを再実行しないようバックエンド側も空にする。
				self.search_backend:query("", function() end)
				if self.prompt then
					self.prompt:render_meta(nil)
				end
				if not self:has_pending_changes() then
					self:redraw()
				end
				return
			end
			local requested = self.search_query
			self.search_backend:query(requested, function(matches, meta)
				if self.closed or self.search_query ~= requested then
					return
				end
				-- 暫定結果の編集開始後に到着したインデックス完了通知で編集中バッファを潰さない。
				if self:has_pending_changes() then
					self.dirty_fs = true
					return
				end
				self.search_matches = matches
				if self.prompt then
					self.prompt:render_meta(meta)
				end
				self:redraw()
			end)
		end,
		on_focus_tree = function()
			if not self.closed and vim.api.nvim_win_is_valid(self.win) then
				vim.api.nvim_set_current_win(self.win)
			end
		end,
		on_clear = function()
			self:clear_search()
		end,
		on_external_close = function()
			if self.closed then
				return
			end
			self.prompt = nil
			if not self:has_pending_changes() then
				self:clear_search()
			end
		end,
	})
end

--- 検索プロンプトを閉じ、通常ツリー表示へ戻す。
function Session:clear_search()
	if self.closed then
		return
	end
	if self:has_pending_changes() then
		vim.notify(
			"sap.nvim: フィルタ中の未保存変更を :w または u で確定してください",
			vim.log.levels.WARN
		)
		return
	end
	if self.prompt then
		self.prompt:close()
		self.prompt = nil
	end
	local had_query = self.search_query ~= ""
	self.search_query = ""
	self.search_matches = nil
	self.search_backend:query("", function() end)
	if vim.api.nvim_win_is_valid(self.win) then
		vim.api.nvim_set_current_win(self.win)
	end
	if had_query then
		self:redraw()
	end
end

--- ルートディレクトリを別パス（親ディレクトリなど）へ切り替える。
---@param new_root string
function Session:change_root(new_root)
	if self:has_pending_changes() then
		vim.notify(
			"sap.nvim: ルート移動前に未保存の変更を :w または u で確定してください",
			vim.log.levels.WARN
		)
		return
	end
	local real = uv.fs_realpath(new_root) or new_root
	local norm = node_mod.normalize_path(real)
	if norm == self.root_path then
		return
	end

	local entries, serr = scanner.scan_dir_sync(norm)
	if not entries then
		vim.notify(
			string.format("sap.nvim: ディレクトリを開けません (%s): %s", norm, tostring(serr)),
			vim.log.levels.ERROR
		)
		return
	end

	self.root_path = norm
	self.tree = node_mod.new(norm)
	self.reload_gen = self.reload_gen + 1
	self.dirty_fs = false
	self.search_backend:stop()
	self.search_backend = search_mod.create(norm)
	self.git_tracker:stop()
	self.git_tracker = git_mod.new(norm)
	self.git_status = {}
	self:clear_search()

	self.tree:set_children(self.tree.root, entries)
	self:redraw({ clear_undo = true })
	self:refresh_git()
end

--- ヘルプフロートを表示する。
function Session:show_help()
	local km = config.get().keymaps
	local lines = {
		" sap.nvim Keymaps & Editing",
		" ──────────────────────────────────────────",
		string.format(" %-10s Open file / Toggle directory", tostring(km.open)),
		string.format(" %-10s Toggle directory expand", tostring(km.toggle_expand)),
		string.format(" %-10s Live fuzzy search (fzf syntax)", tostring(km.search)),
		string.format(" %-10s Clear search filter", tostring(km.clear_search)),
		string.format(" %-10s Go to parent directory", tostring(km.parent)),
		string.format(" %-10s Toggle hidden files", tostring(km.toggle_hidden)),
		string.format(" %-10s Refresh tree / git / search", tostring(km.refresh)),
		string.format(" %-10s Open in split / vsplit", tostring(km.open_split) .. " / " .. tostring(km.open_vsplit)),
		string.format(" %-10s Close explorer", tostring(km.close)),
		"",
		" Buffer Editing (oil-style):",
		"   cw / edit line   Rename file or directory",
		"   o + filename     Create file (trailing / for dir)",
		"   dd               Delete (or cut -> p to move)",
		"   yy -> p          Copy file or directory",
		"   >> / <<          Move into / out of directory",
		"   :w               Apply all changes safely",
	}
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
	vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		width = 50,
		height = #lines,
		row = math.floor((vim.o.lines - #lines) / 2),
		col = math.floor((vim.o.columns - 50) / 2),
		style = "minimal",
		border = "rounded",
		title = " sap.nvim Help ",
		title_pos = "center",
	})
	local function close_help()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	vim.keymap.set("n", "q", close_help, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "<Esc>", close_help, { buffer = buf, silent = true, nowait = true })
end

--- セッションのリソース（augroup・タイマー・fs_event・外部プロセス・確認フロート・プロンプト・ウィンドウ）を完全に解放する。
---@param opts? { keep_window?: boolean, skip_restore_buf?: boolean }
function Session:close(opts)
	if self.closed then
		return
	end
	self.closed = true
	if active_session == self then
		active_session = nil
	end

	pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
	if self.cancel_confirm then
		local cancel = self.cancel_confirm
		self.cancel_confirm = nil
		pcall(cancel)
	end
	if self.diff_timer then
		pcall(function()
			self.diff_timer:stop()
			if not self.diff_timer:is_closing() then
				self.diff_timer:close()
			end
		end)
		self.diff_timer = nil
	end
	if self.watcher then
		self.watcher:stop()
		self.watcher = nil
	end
	if self.search_backend then
		self.search_backend:stop()
	end
	if self.git_tracker then
		self.git_tracker:stop()
	end
	if self.prompt then
		self.prompt:close()
		self.prompt = nil
	end

	if self.kind == "replace" then
		-- replace モードでは既存の編集ウィンドウを閉じず、元のバッファへ戻す。
		if
			not (opts and opts.skip_restore_buf)
			and vim.api.nvim_win_is_valid(self.win)
			and self.prev_buf
			and vim.api.nvim_buf_is_valid(self.prev_buf)
			and self.prev_buf ~= self.buf
		then
			pcall(vim.api.nvim_win_set_buf, self.win, self.prev_buf)
		end
	elseif not (opts and opts.keep_window) and vim.api.nvim_win_is_valid(self.win) then
		-- 最後の 1 ウィンドウだった場合でもエラーにしないよう pcall で閉じる。
		pcall(vim.api.nvim_win_close, self.win, true)
	end

	if vim.api.nvim_buf_is_valid(self.buf) then
		pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
	end
end

--- バッファ固有のキーマップと autocmd を登録する。
function Session:_attach_events()
	local buf = self.buf
	local km = config.get().keymaps
	local map_opts = { buffer = buf, silent = true, nowait = true }

	if km.open then
		vim.keymap.set("n", km.open, function()
			local node = self:node_at_cursor()
			if not node then
				return
			end
			if node_mod.is_dir(node) then
				self:toggle_dir(node)
			else
				self:open_file(node)
			end
		end, map_opts)
	end
	if km.toggle_expand then
		vim.keymap.set("n", km.toggle_expand, function()
			local node = self:node_at_cursor()
			if node and node_mod.is_dir(node) then
				self:toggle_dir(node)
			end
		end, map_opts)
	end
	if km.close then
		vim.keymap.set("n", km.close, function()
			if self:has_pending_changes() then
				vim.notify(
					"sap.nvim: 未保存の変更があります。:w で保存するか :e! / u で破棄してください（強制終了は :q!）",
					vim.log.levels.WARN
				)
				return
			end
			self:close()
		end, map_opts)
	end
	if km.search then
		vim.keymap.set("n", km.search, function()
			self:open_search()
		end, map_opts)
	end
	if km.clear_search then
		vim.keymap.set("n", km.clear_search, function()
			self:clear_search()
		end, map_opts)
	end
	if km.toggle_hidden then
		vim.keymap.set("n", km.toggle_hidden, function()
			if self:has_pending_changes() then
				vim.notify(
					"sap.nvim: 未保存変更を先に :w または u で確定してください",
					vim.log.levels.WARN
				)
				return
			end
			self.show_hidden = not self.show_hidden
			self:redraw()
		end, map_opts)
	end
	if km.refresh then
		vim.keymap.set("n", km.refresh, function()
			if self:has_pending_changes() then
				vim.notify(
					"sap.nvim: 未保存変更を先に :w または u で確定してください",
					vim.log.levels.WARN
				)
				return
			end
			self.dirty_fs = false
			self.search_backend:invalidate()
			self:reload_all()
		end, map_opts)
	end
	if km.parent then
		vim.keymap.set("n", km.parent, function()
			local parent = vim.fn.fnamemodify(self.root_path, ":h")
			if parent and parent ~= "" and parent ~= self.root_path then
				self:change_root(parent)
			end
		end, map_opts)
	end
	if km.open_split then
		vim.keymap.set("n", km.open_split, function()
			local node = self:node_at_cursor()
			if node and not node_mod.is_dir(node) then
				self:open_file(node, "split")
			end
		end, map_opts)
	end
	if km.open_vsplit then
		vim.keymap.set("n", km.open_vsplit, function()
			local node = self:node_at_cursor()
			if node and not node_mod.is_dir(node) then
				self:open_file(node, "vsplit")
			end
		end, map_opts)
	end
	if km.help then
		vim.keymap.set("n", km.help, function()
			self:show_help()
		end, map_opts)
	end

	-- :w による保存フック
	vim.api.nvim_create_autocmd("BufWriteCmd", {
		group = self.augroup,
		buffer = buf,
		callback = function()
			self:save()
		end,
	})

	-- :e! で未保存編集を破棄してツリーを再描画する
	vim.api.nvim_create_autocmd("BufReadCmd", {
		group = self.augroup,
		buffer = buf,
		callback = function()
			if self.closed then
				return
			end
			self.pending_diff = nil
			self.dirty_fs = false
			self:redraw({ clear_undo = true })
		end,
	})

	-- 編集中のリアルタイム Pending ハイライト
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = self.augroup,
		buffer = buf,
		callback = function()
			self:schedule_pending_diff()
		end,
	})

	-- カーソルが Conceal された `/0001 ` 領域に乗った場合はファイル名先頭へ自然にスナップする。
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = self.augroup,
		buffer = buf,
		callback = function()
			if not vim.api.nvim_win_is_valid(self.win) then
				return
			end
			local mode = vim.api.nvim_get_mode().mode
			if mode ~= "n" and mode ~= "i" then
				return
			end
			local cur = vim.api.nvim_win_get_cursor(self.win)
			local line = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1]
			if not line then
				return
			end
			local indent_len, id, name_col = render.parse_line_layout(line)
			if id and cur[2] >= indent_len and cur[2] < name_col then
				pcall(vim.api.nvim_win_set_cursor, self.win, { cur[1], name_col })
			end
		end,
	})

	-- Insert モードでファイル名先頭から `<BS>` を押しても Conceal ID (`/0001 `) を削らないようにする。
	vim.keymap.set("i", "<BS>", function()
		if not vim.api.nvim_win_is_valid(self.win) then
			return "<BS>"
		end
		local cur = vim.api.nvim_win_get_cursor(self.win)
		local line = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1] or ""
		local indent_len, id, name_col = render.parse_line_layout(line)
		if id and cur[2] > indent_len and cur[2] <= name_col then
			return ""
		end
		return "<BS>"
	end, { buffer = buf, expr = true, silent = true })

	-- `cc` / `S` は行全体置換で Conceal ID を消してしまうため、ID 付き行ではファイル名部分だけを変更する。
	local function change_name_preserving_id(fallback_key)
		return function()
			if not vim.api.nvim_win_is_valid(self.win) then
				return
			end
			local cur = vim.api.nvim_win_get_cursor(self.win)
			local line = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1] or ""
			local _, id, name_col = render.parse_line_layout(line)
			if not id then
				vim.api.nvim_feedkeys(fallback_key, "n", false)
				return
			end
			vim.api.nvim_buf_set_text(buf, cur[1] - 1, name_col, cur[1] - 1, #line, { "" })
			pcall(vim.api.nvim_win_set_cursor, self.win, { cur[1], name_col })
			vim.cmd("startinsert!")
		end
	end
	vim.keymap.set("n", "cc", change_name_preserving_id("cc"), map_opts)
	vim.keymap.set("n", "S", change_name_preserving_id("S"), map_opts)

	-- `I` は ID 先頭の `/` ではなくファイル名先頭から挿入を開始する。
	vim.keymap.set("n", "I", function()
		if not vim.api.nvim_win_is_valid(self.win) then
			return
		end
		local cur = vim.api.nvim_win_get_cursor(self.win)
		local line = vim.api.nvim_buf_get_lines(buf, cur[1] - 1, cur[1], false)[1] or ""
		local _, id, name_col = render.parse_line_layout(line)
		if not id then
			vim.api.nvim_feedkeys("I", "n", false)
			return
		end
		pcall(vim.api.nvim_win_set_cursor, self.win, { cur[1], name_col })
		vim.cmd("startinsert")
	end, map_opts)

	-- Neovim 未保存バッファ状態（Layer 3）のリアルタイム追従。
	-- BufModifiedSet は Neovim バージョンによって存在しないことがあるため存在確認してから登録する。
	if config.get().status.buf_modified then
		local function refresh_buf_modified(args)
			if self.closed or (args and args.buf == self.buf) then
				return
			end
			self.buf_modified = collect_modified_buffers()
			self:refresh_decorations()
		end

		local mod_events = { "BufWritePost", "BufDelete", "TextChanged", "TextChangedI", "BufEnter" }
		if vim.fn.exists("##BufModifiedSet") == 1 then
			mod_events[#mod_events + 1] = "BufModifiedSet"
		end
		vim.api.nvim_create_autocmd(mod_events, {
			group = self.augroup,
			callback = refresh_buf_modified,
		})
		vim.api.nvim_create_autocmd("OptionSet", {
			group = self.augroup,
			pattern = "modified",
			callback = refresh_buf_modified,
		})
	end

	-- ウィンドウが外部コマンド（:q 等）で閉じられた場合も確実に後始末する。
	vim.api.nvim_create_autocmd("WinClosed", {
		group = self.augroup,
		pattern = tostring(self.win),
		callback = function()
			vim.schedule(function()
				self:close({ keep_window = true })
			end)
		end,
	})
end

--- root 外の実体パスを、ツリー内の symlink ディレクトリ経由のパスへ逆引きする。
--- Neovim はバッファ名のディレクトリ部分の symlink を解決してしまうため、
--- 読み込み済みのリンクノードの実体と前方一致するかで元の位置を推定する。
---@param real_path string
---@return string?
function Session:_rel_via_dir_link(real_path)
	local best_rel, best_len = nil, -1
	for path, node in pairs(self.tree.by_path) do
		if node.type == "link" and node.link_target_type == "directory" then
			local link_real = uv.fs_realpath(path)
			local suffix = link_real and relative_to_root(real_path, node_mod.normalize_path(link_real))
			local link_rel = relative_to_root(path, self.root_path)
			-- 入れ子のリンクがある場合は最も深い（実体パスが長い）リンクを優先する。
			if suffix and link_rel and #link_real > best_len then
				best_rel, best_len = link_rel .. "/" .. suffix, #link_real
			end
		end
	end
	return best_rel
end

--- 開かれたファイルパスを、ツリー上の root からの相対パスへ対応付ける。
--- symlink ファイルはリンク自体を見せたいため、まず末尾要素を解決せずに試し、
--- 見つからなければ完全に解決したパス、ツリー内の symlink ディレクトリ経由（同じ順）で試す。
---@param filepath string
---@return string?
function Session:_relative_path_in_tree(filepath)
	local abs = node_mod.normalize_path(vim.fn.fnamemodify(filepath, ":p"))
	local parent_real = resolve_path_realpath(vim.fn.fnamemodify(abs, ":h"))
	local link_kept = node_mod.join_path(parent_real, vim.fn.fnamemodify(abs, ":t"))
	local full_real = resolve_path_realpath(abs)
	local candidates = {
		function()
			return relative_to_root(link_kept, self.root_path)
		end,
		function()
			return relative_to_root(full_real, self.root_path)
		end,
		function()
			return self:_rel_via_dir_link(link_kept)
		end,
		function()
			return self:_rel_via_dir_link(full_real)
		end,
	}
	-- どの候補も実在しない（未保存の新規ファイル等）場合は、最初の候補で最深の既存祖先まで辿る。
	local fallback = nil
	for _, candidate in ipairs(candidates) do
		local rel = candidate()
		if rel then
			if uv.fs_lstat(node_mod.join_path(self.root_path, rel)) then
				return rel
			end
			fallback = fallback or rel
		end
	end
	return fallback
end

--- 指定ファイル（または最も深い既存祖先ディレクトリ）まで親ディレクトリを展開し、カーソルをフォーカスする。
---@param filepath string
---@param opts? { redraw?: boolean }
---@return string? focused_path
function Session:reveal(filepath, opts)
	if self.closed or not filepath or filepath == "" then
		return nil
	end
	local rel = self:_relative_path_in_tree(filepath)
	if not rel then
		return nil
	end
	local parts = vim.split(rel, "/", { plain = true, trimempty = true })
	if #parts == 0 then
		return nil
	end

	-- 対象パスまたは祖先ディレクトリに隠しエントリが含まれる場合は表示を有効化して見つけられるようにする。
	for _, part in ipairs(parts) do
		if node_mod.is_hidden(part) then
			self.show_hidden = true
			break
		end
	end

	local cur_node = self.tree.root
	local deepest_path = nil
	for idx, part in ipairs(parts) do
		local next_path = node_mod.join_path(cur_node.path, part)
		local child = self.tree.by_path[next_path]
		-- 折り畳み中のディレクトリは監視が外れるため、nvim 外で作られたファイルがキャッシュに無いことがある。
		if not child and cur_node.loaded then
			local entries = scanner.scan_dir_sync(cur_node.path)
			if entries then
				self.tree:set_children(cur_node, entries)
				child = self.tree.by_path[next_path]
			end
		end
		if not child then
			break
		end
		deepest_path = child.path
		local is_last = (idx == #parts)
		if not is_last and node_mod.is_dir(child) then
			child.expanded = true
			if not child.loaded then
				local entries = scanner.scan_dir_sync(child.path)
				if entries then
					self.tree:set_children(child, entries)
				else
					break
				end
			end
			cur_node = child
		else
			break
		end
	end

	if not deepest_path then
		return nil
	end

	if not opts or opts.redraw ~= false then
		self:redraw({ clear_undo = true, keep_cursor_path = deepest_path })
		if vim.api.nvim_win_is_valid(self.win) then
			local lnum = vim.api.nvim_win_get_cursor(self.win)[1]
			if lnum > 1 then
				pcall(vim.api.nvim_win_call, self.win, function()
					vim.cmd("normal! zz")
				end)
			end
		end
	end

	return deepest_path
end

--- 新しいエクスプローラセッションを開く。
---@param opts? { path?: string, kind?: "sidebar"|"float"|"replace", position?: "left"|"right", reveal?: string|boolean }
---@return SapSession?
function M.open(opts)
	highlights.setup()
	opts = opts or {}

	local cfg = config.get()
	local source_win = vim.api.nvim_get_current_win()
	local reveal_target = nil
	if type(opts.reveal) == "string" then
		reveal_target = opts.reveal
	elseif opts.reveal ~= false and (opts.reveal == true or cfg.view.reveal_on_open) then
		reveal_target = find_current_filepath()
	end

	local requested_position = opts.position ~= nil and config.normalize_position(opts.position) or nil
	local requested_kind = opts.kind
	-- position を明示した呼び出しはサイドバー配置を意図するため、kind 未指定時は sidebar とみなす。
	if requested_position ~= nil and not requested_kind then
		requested_kind = "sidebar"
	end
	local effective_path = opts.path

	local reopen_active = false
	if active_session and not active_session.closed then
		if vim.api.nvim_win_is_valid(active_session.win) then
			local want_kind = requested_kind or active_session.kind
			local want_position = requested_position or active_session.position
			-- 別タブで開いている場合はそのタブへ飛ばさず、呼び出したタブへ開き直す。
			local in_other_tab = vim.api.nvim_win_get_tabpage(active_session.win) ~= vim.api.nvim_get_current_tabpage()
			local layout_changed = in_other_tab
				or want_kind ~= active_session.kind
				or (want_kind == "sidebar" and want_position ~= active_session.position)

			if not layout_changed then
				if source_win ~= active_session.win and not is_float_win(source_win) then
					active_session.prev_win = source_win
				end
				vim.api.nvim_set_current_win(active_session.win)
				if effective_path then
					active_session:change_root(effective_path)
				end
				if reveal_target and not active_session:has_pending_changes() and active_session.search_query == "" then
					active_session:reveal(reveal_target)
				end
				return active_session
			end

			if active_session:has_pending_changes() then
				if in_other_tab then
					-- 呼び出し元のタブに留まり、別タブの未保存編集は破棄も移動もしない。
					vim.notify(
						"sap.nvim: 別タブの sap に未保存の変更があります。そのタブで :w または u で確定してください",
						vim.log.levels.WARN
					)
					return active_session
				end
				vim.notify(
					"sap.nvim: レイアウト変更前に未保存の変更を :w または u で確定してください",
					vim.log.levels.WARN
				)
				vim.api.nvim_set_current_win(active_session.win)
				return active_session
			end

			-- サイドバーがタブ内唯一の通常ウィンドウの場合は、閉じてタブごと消滅させずに位置属性のみ切り替える。
			if not in_other_tab and want_kind == "sidebar" and active_session.kind == "sidebar" then
				local tab = vim.api.nvim_win_get_tabpage(active_session.win)
				local regular_wins = 0
				for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
					local wcfg = vim.api.nvim_win_get_config(w)
					local is_float = wcfg and wcfg.relative and wcfg.relative ~= ""
					local is_spacer = active_session.prompt and active_session.prompt.spacer_win == w
					if not is_float and not is_spacer then
						regular_wins = regular_wins + 1
					end
				end
				if regular_wins <= 1 then
					if effective_path then
						active_session:change_root(effective_path)
					end
					active_session.position = want_position
					vim.api.nvim_set_current_win(active_session.win)
					return active_session
				end
			end

			effective_path = effective_path or active_session.root_path
			requested_kind = want_kind
			requested_position = want_position
			reopen_active = true
		else
			active_session:close()
		end
	end

	-- 既存セッションを閉じる前に新しいルートの存在・読み込み可能性を検証し、失敗時は既存セッションを保持する。
	local raw_root = effective_path or vim.fn.getcwd()
	local real_root = uv.fs_realpath(raw_root) or raw_root
	local root_path = node_mod.normalize_path(real_root)
	local entries, serr = scanner.scan_dir_sync(root_path)
	if not entries then
		vim.notify(
			string.format("sap.nvim: ディレクトリを開けません (%s): %s", root_path, tostring(serr)),
			vim.log.levels.ERROR
		)
		return nil
	end

	if reopen_active and active_session and not active_session.closed then
		active_session:close()
	end

	local prev_win = vim.api.nvim_get_current_win()
	local prev_buf = vim.api.nvim_get_current_buf()
	local kind = requested_kind or cfg.view.kind
	local position = requested_position or config.normalize_position(cfg.view.position)

	local buf = vim.api.nvim_create_buf(false, true)
	local sid = next_session_id
	next_session_id = sid + 1

	vim.api.nvim_buf_set_name(buf, "sap://" .. sid .. "/" .. root_path)
	vim.api.nvim_set_option_value("buftype", "acwrite", { buf = buf })
	vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
	vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
	vim.api.nvim_set_option_value("filetype", "sap", { buf = buf })
	vim.api.nvim_set_option_value("shiftwidth", cfg.view.indent_width, { buf = buf })
	vim.api.nvim_set_option_value("tabstop", cfg.view.indent_width, { buf = buf })
	vim.api.nvim_set_option_value("expandtab", true, { buf = buf })

	local win = open_window(buf, kind, root_path, position)
	render.setup_conceal(win, buf)

	local augroup = vim.api.nvim_create_augroup("SapSession_" .. sid, { clear = true })
	local tree = node_mod.new(root_path)

	---@type SapSession
	local session = setmetatable({
		id = sid,
		root_path = root_path,
		kind = kind,
		position = position,
		buf = buf,
		win = win,
		prev_win = prev_win,
		prev_buf = prev_buf,
		tree = tree,
		rows = {},
		rows_by_id = {},
		snapshot = { root_path = root_path, visible_ids = {}, nodes_by_id = {} },
		show_hidden = cfg.view.show_hidden,
		search_query = "",
		search_matches = nil,
		search_backend = search_mod.create(root_path),
		prompt = nil,
		git_tracker = git_mod.new(root_path),
		git_status = {},
		buf_modified = collect_modified_buffers(),
		pending_diff = nil,
		watcher = nil,
		augroup = augroup,
		diff_timer = nil,
		cancel_confirm = nil,
		reload_gen = 0,
		dirty_fs = false,
		rendering = false,
		closed = false,
	}, Session)

	if cfg.status.watch then
		session.watcher = watcher_mod.new(function()
			if session.closed then
				return
			end
			if session:has_pending_changes() then
				-- 編集中に外部変更でバッファを上書きしないよう保留し、編集解消後に再読込する。
				session.dirty_fs = true
				return
			end
			session.search_backend:invalidate()
			session:reload_all()
		end)
	end

	active_session = session
	session:_attach_events()

	session.tree:set_children(session.tree.root, entries)
	local revealed_path = reveal_target and session:reveal(reveal_target, { redraw = false }) or nil
	session:redraw({ clear_undo = true, keep_cursor_path = revealed_path })
	if revealed_path and vim.api.nvim_win_is_valid(session.win) then
		local lnum = vim.api.nvim_win_get_cursor(session.win)[1]
		if lnum > 1 then
			pcall(vim.api.nvim_win_call, session.win, function()
				vim.cmd("normal! zz")
			end)
		end
	end
	session:refresh_git()

	return session
end

--- 別タブの sap を閉じるだけで終わらないよう、toggle/reveal はカレントタブ上のセッションだけを対象にする。
---@return boolean
local function active_session_in_current_tab()
	return active_session ~= nil
		and not active_session.closed
		and vim.api.nvim_win_is_valid(active_session.win)
		and vim.api.nvim_win_get_tabpage(active_session.win) == vim.api.nvim_get_current_tabpage()
end

---@return SapSession?
function M.current()
	if active_session and not active_session.closed then
		return active_session
	end
	return nil
end

function M.close()
	if active_session then
		active_session:close()
	end
end

---@param opts? { path?: string, kind?: "sidebar"|"float"|"replace", position?: "left"|"right", reveal?: string|boolean }
---@return SapSession?
function M.toggle(opts)
	if active_session_in_current_tab() then
		active_session:close()
		return nil
	end
	return M.open(opts)
end

---@param filepath? string
---@return SapSession?
function M.reveal(filepath)
	local target = filepath or find_current_filepath()
	if active_session_in_current_tab() then
		vim.api.nvim_set_current_win(active_session.win)
		if target and not active_session:has_pending_changes() and active_session.search_query == "" then
			active_session:reveal(target)
		end
		return active_session
	end
	return M.open({ reveal = target or true })
end

return M
