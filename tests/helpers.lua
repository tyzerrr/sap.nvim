local M = {}

local uv = vim.uv or vim.loop

--- 一時ディレクトリを作成し、実パス（macOS の /var -> /private/var を解決済み）を返す。
---@return string
function M.create_tmpdir()
	local raw = vim.fn.tempname()
	vim.fn.mkdir(raw, "p")
	return uv.fs_realpath(raw) or raw
end

--- ディレクトリを再帰削除する。
---@param dir string
function M.rm_rf(dir)
	if dir and dir ~= "" and vim.fn.isdirectory(dir) == 1 then
		vim.fn.delete(dir, "rf")
	end
end

--- 指定構造のファイル・ディレクトリを一括生成する。
--- value が string ならファイル内容、table ならサブディレクトリ。
---@param base string
---@param spec table<string, string|table>
function M.populate(base, spec)
	for name, val in pairs(spec) do
		local path = base .. "/" .. name
		if type(val) == "table" then
			vim.fn.mkdir(path, "p")
			M.populate(path, val)
		else
			local parent = vim.fn.fnamemodify(path, ":h")
			vim.fn.mkdir(parent, "p")
			local fd = assert(uv.fs_open(path, "w", 420))
			uv.fs_write(fd, tostring(val))
			uv.fs_close(fd)
		end
	end
end

--- 同期的に git コマンドを実行してテスト用リポジトリを初期化する。
---@param dir string
---@param args string[]
---@return vim.SystemCompleted
function M.git(dir, args)
	local cmd = vim.list_extend({ "git", "-C", dir }, args)
	local res = vim.system(cmd, { text = true }):wait()
	assert(res.code == 0, string.format("git %s failed: %s", table.concat(args, " "), res.stderr or ""))
	return res
end

--- テスト用の実 git リポジトリを作成する。
---@param dir string
function M.init_git_repo(dir)
	M.git(dir, { "init", "-b", "main" })
	M.git(dir, { "config", "user.name", "Test User" })
	M.git(dir, { "config", "user.email", "test@example.com" })
	M.git(dir, { "config", "commit.gpgsign", "false" })
end

--- 条件関数が true を返すまで待機する（固定 sleep を避けるため vim.wait を使用）。
---@param pred fun(): boolean
---@param timeout_ms? number
---@param interval_ms? number
function M.wait_until(pred, timeout_ms, interval_ms)
	local ok = vim.wait(timeout_ms or 3000, pred, interval_ms or 10)
	assert(ok, "wait_until timed out")
end

--- パスが存在するかを返す。
---@param path string
---@return boolean
function M.exists(path)
	return uv.fs_stat(path) ~= nil
end

--- ファイル内容を読み取る。
---@param path string
---@return string
function M.read_file(path)
	local fd = assert(uv.fs_open(path, "r", 438))
	local stat = assert(uv.fs_fstat(fd))
	local data = uv.fs_read(fd, stat.size, 0) or ""
	uv.fs_close(fd)
	return data
end

return M
