local node_mod = require("sap.tree.node")

local M = {}

-- 親ディレクトリへ伝播する際の優先度（数値が大きいほど強い）。Ignored (!) は親に伝播させない。
local PRIORITY = {
	["?"] = 1,
	["A"] = 2,
	["R"] = 3,
	["M"] = 4,
	["D"] = 5,
	["U"] = 6,
}

--- porcelain v1 の 2 文字ステータスコード（XY）を単一表示コードへ正規化する。
---@param x string
---@param y string
---@return string
local function normalize_xy(x, y)
	if x == "?" and y == "?" then
		return "?"
	end
	if x == "!" and y == "!" then
		return "!"
	end
	if x == "U" or y == "U" or (x == "A" and y == "A") or (x == "D" and y == "D") then
		return "U"
	end
	if x == "R" or y == "R" then
		return "R"
	end
	if y == "M" or x == "M" then
		return "M"
	end
	if y == "D" or x == "D" then
		return "D"
	end
	if x == "A" or y == "A" then
		return "A"
	end
	return "M"
end

--- `git status --porcelain=v1 -z -uall --ignored=matching` の生出力をパースし、
--- 絶対パス -> ステータスコードのマップ（親ディレクトリ伝播込み）を返す。
---@param output string
---@param git_root string
---@return table<string, string>
function M.parse_porcelain_z(output, git_root)
	local norm_root = node_mod.normalize_path(git_root)
	local status_map = {}
	if not output or output == "" then
		return status_map
	end

	-- NUL 区切りレコードを順に走査（Rename/Copy のみ 2 番目の NUL トークンに旧パスが続く）
	local records = vim.split(output, "\0", { plain = true })
	local i = 1
	local n = #records
	while i <= n do
		local rec = records[i]
		i = i + 1
		if rec and #rec >= 4 then
			local x = rec:sub(1, 1)
			local y = rec:sub(2, 2)
			local rel_path = rec:sub(4)

			-- Rename / Copy は直後に元パスレコードが続くため消費する。
			if x == "R" or x == "C" or y == "R" or y == "C" then
				i = i + 1
			end

			local code = normalize_xy(x, y)
			local clean_rel = rel_path:gsub("/+$", "")
			if clean_rel ~= "" then
				local full = node_mod.normalize_path(node_mod.join_path(norm_root, clean_rel))
				local prev = status_map[full]
				if not prev or (PRIORITY[code] or 0) > (PRIORITY[prev] or 0) then
					status_map[full] = code
				end

				-- Ignored (!) 以外の変更状態は祖先ディレクトリへバブルアップする。
				local prio = PRIORITY[code]
				if prio then
					local cur = vim.fn.fnamemodify(full, ":h")
					while cur and #cur >= #norm_root and cur ~= "" do
						local cur_norm = node_mod.normalize_path(cur)
						local cur_prev = status_map[cur_norm]
						if not cur_prev or prio > (PRIORITY[cur_prev] or 0) then
							status_map[cur_norm] = code
						end
						if cur_norm == norm_root or cur_norm == "/" then
							break
						end
						local next_cur = vim.fn.fnamemodify(cur_norm, ":h")
						if next_cur == cur_norm then
							break
						end
						cur = next_cur
					end
				end
			end
		end
	end

	return status_map
end

---@class SapGitTracker
---@field root_path string
---@field git_root? string
---@field checked_root boolean
---@field proc? vim.SystemObj
---@field gen integer
local Tracker = {}
Tracker.__index = Tracker

---@param root_path string
---@return SapGitTracker
function M.new(root_path)
	return setmetatable({
		root_path = node_mod.normalize_path(root_path),
		git_root = nil,
		checked_root = false,
		proc = nil,
		gen = 0,
	}, Tracker)
end

function Tracker:stop()
	self.gen = self.gen + 1
	if self.proc then
		pcall(function()
			self.proc:kill(15)
		end)
		self.proc = nil
	end
end

--- Git ステータスを非同期に取得し、コールバックへ絶対パス->ステータスマップを渡す。
---@param callback fun(status_map: table<string, string>)
function Tracker:refresh(callback)
	if vim.fn.executable("git") ~= 1 then
		vim.schedule(function()
			callback({})
		end)
		return
	end

	self:stop()
	local my_gen = self.gen

	local function run_status(git_root)
		local ok, proc = pcall(vim.system, {
			"git",
			"-C",
			git_root,
			"status",
			"--porcelain=v1",
			"-z",
			"-uall",
			"--ignored=matching",
		}, { text = false }, function(res)
			vim.schedule(function()
				if my_gen ~= self.gen then
					return
				end
				self.proc = nil
				if res.code == 0 and res.stdout then
					callback(M.parse_porcelain_z(res.stdout, git_root))
				else
					callback({})
				end
			end)
		end)
		if ok then
			self.proc = proc
		else
			vim.schedule(function()
				callback({})
			end)
		end
	end

	if self.checked_root then
		if self.git_root then
			run_status(self.git_root)
		else
			vim.schedule(function()
				callback({})
			end)
		end
		return
	end

	local ok, proc = pcall(vim.system, {
		"git",
		"-C",
		self.root_path,
		"rev-parse",
		"--show-toplevel",
	}, { text = true }, function(res)
		vim.schedule(function()
			if my_gen ~= self.gen then
				return
			end
			self.proc = nil
			self.checked_root = true
			if res.code == 0 and res.stdout then
				local top = vim.trim(res.stdout)
				if top ~= "" then
					-- macOS の /var -> /private/var 差異を揃えるため realpath で正規化する。
					local real = (vim.uv or vim.loop).fs_realpath(top) or top
					self.git_root = node_mod.normalize_path(real)
					run_status(self.git_root)
					return
				end
			end
			callback({})
		end)
	end)
	if ok then
		self.proc = proc
	else
		vim.schedule(function()
			callback({})
		end)
	end
end

return M
