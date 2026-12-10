local config = require("sap.config")
local matcher = require("sap.search.matcher")
local node_mod = require("sap.tree.node")

local M = {}

local uv = vim.uv or vim.loop

---@class SapSearchCandidate
---@field rel_path string
---@field is_dir boolean

---@class SapSearchMatch
---@field rel_path string
---@field is_dir boolean
---@field score number
---@field positions integer[]

---@class SapLuaSearchBackend
---@field root_path string
---@field candidates SapSearchCandidate[]
---@field index_ready boolean
---@field indexing boolean
---@field index_gen integer
---@field proc? vim.SystemObj
---@field gen integer
---@field last_query string
---@field last_pool? SapSearchCandidate[]
---@field last_pool_query string
---@field pending_cb? fun(results: SapSearchMatch[], meta: { total: integer, matched: integer, elapsed_ms: number, indexing: boolean })
local Backend = {}
Backend.__index = Backend

--- 利用可能なファイル列挙 CLI（fd / fdfind / rg / find）を検出して NUL 区切りコマンド配列を組み立てる。
---@param cfg SapSearchConfig
---@return string[]? cmd, string tool_name
local function build_list_cmd(cfg)
	local fd_bin = nil
	if vim.fn.executable("fd") == 1 then
		fd_bin = "fd"
	elseif vim.fn.executable("fdfind") == 1 then
		fd_bin = "fdfind"
	end

	if fd_bin then
		local cmd = { fd_bin, "--print0", "--color=never", "--strip-cwd-prefix", "--path-separator=/" }
		if cfg.hidden then
			cmd[#cmd + 1] = "--hidden"
			cmd[#cmd + 1] = "--exclude"
			cmd[#cmd + 1] = ".git"
		end
		if cfg.ignored then
			cmd[#cmd + 1] = "--no-ignore"
		end
		return cmd, fd_bin
	end

	if vim.fn.executable("rg") == 1 then
		local cmd = { "rg", "--files", "--null", "--color=never", "--path-separator=/" }
		if cfg.hidden then
			cmd[#cmd + 1] = "--hidden"
			cmd[#cmd + 1] = "--glob"
			cmd[#cmd + 1] = "!.git"
		end
		if cfg.ignored then
			cmd[#cmd + 1] = "--no-ignore"
		end
		return cmd, "rg"
	end

	if vim.fn.executable("find") == 1 then
		return { "find", ".", "-mindepth", "1", "-not", "-path", "*/.git/*", "-print0" }, "find"
	end

	return nil, "uv"
end

--- 外部 CLI が一切ない環境向けの libuv 再帰スキャンフォールバック。
---@param root_path string
---@param hidden boolean
---@return SapSearchCandidate[]
local function scan_fallback_uv(root_path, hidden)
	local results = {}
	local function walk(dir, rel_prefix)
		local handle = uv.fs_scandir(dir)
		if not handle then
			return
		end
		while true do
			local name, etype = uv.fs_scandir_next(handle)
			if not name then
				break
			end
			if name ~= ".git" and (hidden or name:sub(1, 1) ~= ".") then
				local rel = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
				local is_dir = (etype == "directory")
				results[#results + 1] = { rel_path = rel, is_dir = is_dir }
				if is_dir then
					walk(dir .. "/" .. name, rel)
				end
			end
		end
	end
	walk(root_path, "")
	return results
end

---@param root_path string
---@return SapLuaSearchBackend
function M.new(root_path)
	return setmetatable({
		root_path = node_mod.normalize_path(root_path),
		candidates = {},
		index_ready = false,
		indexing = false,
		index_gen = 0,
		proc = nil,
		gen = 0,
		last_query = "",
		last_pool = nil,
		last_pool_query = "",
		pending_cb = nil,
	}, Backend)
end

--- 実行中の列挙プロセスと世代処理を安全に停止する。
function Backend:stop()
	self.gen = self.gen + 1
	self.index_gen = self.index_gen + 1
	self.indexing = false
	self.pending_cb = nil
	if self.proc then
		pcall(function()
			self.proc:kill(15)
		end)
		self.proc = nil
	end
end

--- キャッシュを破棄する（FS 変更検知時やリフレッシュ時に呼ぶ）。
function Backend:invalidate()
	self:stop()
	self.candidates = {}
	self.index_ready = false
	self.last_query = ""
	self.last_pool = nil
	self.last_pool_query = ""
end

--- プロジェクト配下の候補一覧を非同期にインデックスする。
---@param on_update? fun()
function Backend:ensure_index(on_update)
	if self.index_ready or self.indexing then
		return
	end
	local cfg = config.get().search
	self.index_gen = self.index_gen + 1
	local my_index_gen = self.index_gen
	self.indexing = true
	self.candidates = {}
	local cmd, tool = build_list_cmd(cfg)

	if not cmd then
		self.candidates = scan_fallback_uv(self.root_path, cfg.hidden)
		self.index_ready = true
		self.indexing = false
		if on_update then
			vim.schedule(function()
				if my_index_gen == self.index_gen then
					on_update()
				end
			end)
		end
		return
	end

	local partial = ""

	local function ingest_chunk(data)
		if not data or data == "" then
			return
		end
		local text = partial .. data
		local last_sep = 0
		for sep_pos in text:gmatch("()%z") do
			local line = text:sub(last_sep + 1, sep_pos - 1)
			last_sep = sep_pos
			if line ~= "" then
				if tool == "find" then
					line = line:gsub("^%./", "")
				end
				local is_dir = line:sub(-1) == "/"
				local rel = is_dir and line:sub(1, -2) or line
				if rel ~= "" and rel ~= "." then
					self.candidates[#self.candidates + 1] = {
						rel_path = rel,
						is_dir = is_dir,
					}
				end
			end
		end
		partial = text:sub(last_sep + 1)
	end

	local ok, proc = pcall(vim.system, cmd, {
		cwd = self.root_path,
		text = false,
		stdout = function(err, data)
			if err or not data then
				return
			end
			vim.schedule(function()
				-- stop() や別世代の ensure_index() 後に届いた遅延チャンクを完全に無視する。
				if my_index_gen ~= self.index_gen or not self.indexing then
					return
				end
				ingest_chunk(data)
				if on_update then
					on_update()
				end
			end)
		end,
	}, function(res)
		vim.schedule(function()
			if my_index_gen ~= self.index_gen or not self.indexing then
				return
			end
			if partial ~= "" then
				ingest_chunk("\0")
			end
			self.proc = nil
			self.indexing = false
			-- 異常終了（権限エラー等）時は部分結果を完了キャッシュにせず再試行可能に残す。
			if res and res.code == 0 then
				self.index_ready = true
			end
			if self.pending_cb and self.last_query ~= "" then
				self:query(self.last_query, self.pending_cb)
			elseif on_update then
				on_update()
			end
		end)
	end)

	if ok then
		self.proc = proc
	else
		self.candidates = scan_fallback_uv(self.root_path, cfg.hidden)
		self.index_ready = true
		self.indexing = false
		if on_update then
			vim.schedule(function()
				if my_index_gen == self.index_gen then
					on_update()
				end
			end)
		end
	end
end

--- 前回完了した候補集合（pool_query）から増分絞り込みが可能かを判定する。
--- 演算子（!, $, ^, '）の解釈が変化する遷移では安全のため全件走査へ戻す。
---@param prev string
---@param cur string
---@return boolean
local function can_refine_incrementally(prev, cur)
	if prev == "" or #cur <= #prev then
		return false
	end
	if cur:sub(1, #prev) ~= prev then
		return false
	end
	if prev:find("[!$^']") or cur:find("[!$^']") then
		return false
	end
	return true
end

--- タイムスライシング付き非同期ファジー検索を実行する。
---@param query string
---@param callback fun(results: SapSearchMatch[], meta: { total: integer, matched: integer, elapsed_ms: number, indexing: boolean })
function Backend:query(query, callback)
	local cfg = config.get().search
	self.gen = self.gen + 1
	local my_gen = self.gen
	self.pending_cb = callback

	local start_ns = uv.hrtime()
	local trimmed = vim.trim(query or "")

	if trimmed == "" then
		self.last_query = ""
		self.last_pool = nil
		self.last_pool_query = ""
		callback({}, {
			total = #self.candidates,
			matched = 0,
			elapsed_ms = 0,
			indexing = self.indexing,
		})
		return
	end

	-- まだインデックス未開始なら起動し、チャンク到着ごとに再実行する。
	if not self.index_ready and not self.indexing then
		self.last_query = trimmed
		self:ensure_index(function()
			if self.pending_cb and self.last_query ~= "" then
				self:query(self.last_query, self.pending_cb)
			end
		end)
	end

	local pool = self.candidates
	if self.index_ready and self.last_pool and can_refine_incrementally(self.last_pool_query, trimmed) then
		pool = self.last_pool
	end
	self.last_query = trimmed

	local compiled = matcher.compile(trimmed, {
		smartcase = cfg.smartcase,
		ignorecase = cfg.ignorecase,
		filename_bonus = cfg.filename_bonus,
	})

	local budget_ns = (cfg.tick_budget_ms or 8) * 1e6
	local max_results = cfg.max_results or 200
	local total = #pool
	local idx = 1
	local matched_items = {}
	local next_pool = {}

	local function step()
		if my_gen ~= self.gen then
			return
		end
		local tick_start = uv.hrtime()
		local batch_check = 0

		while idx <= total do
			local cand = pool[idx]
			idx = idx + 1
			local s, pos = matcher.match(compiled, cand.rel_path)
			if s ~= nil then
				matched_items[#matched_items + 1] = {
					rel_path = cand.rel_path,
					is_dir = cand.is_dir,
					score = s,
					positions = pos or {},
				}
				next_pool[#next_pool + 1] = cand
			end

			batch_check = batch_check + 1
			-- hrtime のシステムコール頻度を抑えるため 256 件ごとにフレーム予算を確認する。
			if batch_check >= 256 then
				batch_check = 0
				if (uv.hrtime() - tick_start) >= budget_ns then
					vim.schedule(step)
					return
				end
			end
		end

		if my_gen ~= self.gen then
			return
		end

		-- 完了時のみ last_pool と対応するクエリをペアで更新し、中断クエリとの不整合を防ぐ。
		if self.index_ready then
			self.last_pool = next_pool
			self.last_pool_query = trimmed
		end

		table.sort(matched_items, function(a, b)
			if a.score ~= b.score then
				return a.score > b.score
			end
			return a.rel_path < b.rel_path
		end)

		local top = matched_items
		if #matched_items > max_results then
			top = {}
			for i = 1, max_results do
				top[i] = matched_items[i]
			end
		end

		local elapsed_ms = (uv.hrtime() - start_ns) / 1e6
		callback(top, {
			total = #self.candidates,
			matched = #matched_items,
			elapsed_ms = elapsed_ms,
			indexing = self.indexing,
		})
	end

	step()
end

return M
