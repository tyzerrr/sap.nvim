local config = require("sap.config")
local lsp_hook = require("sap.fs.lsp")

local M = {}

local uv = vim.uv or vim.loop

--- パスの深さ（`/` の数）を返す。
---@param path string
---@return integer
local function path_depth(path)
	local _, c = path:gsub("/", "")
	return c
end

--- パスが存在するか（壊れたシンボリックリンクも含む）を返す。
---@param path string
---@return boolean
local function path_exists(path)
	return uv.fs_lstat(path) ~= nil
end

--- ファイルまたはディレクトリを再帰的にコピーする（シンボリックリンクはリンクとして複製）。
---@param src string
---@param dst string
---@return boolean ok, string? err
local function copy_recursive(src, dst)
	local lstat, lerr = uv.fs_lstat(src)
	if not lstat then
		return false, lerr or ("コピー元が見つかりません: " .. src)
	end
	if path_exists(dst) then
		return false, "コピー先が既に存在します: " .. dst
	end

	local parent = vim.fn.fnamemodify(dst, ":h")
	vim.fn.mkdir(parent, "p")

	if lstat.type == "link" then
		local target, rerr = uv.fs_readlink(src)
		if not target then
			return false, rerr
		end
		local ok, serr = uv.fs_symlink(target, dst)
		return ok ~= nil, serr
	elseif lstat.type == "directory" then
		vim.fn.mkdir(dst, "p")
		local handle, herr = uv.fs_scandir(src)
		if not handle then
			return false, herr
		end
		while true do
			local name = uv.fs_scandir_next(handle)
			if not name then
				break
			end
			local ok, cerr = copy_recursive(src .. "/" .. name, dst .. "/" .. name)
			if not ok then
				return false, cerr
			end
		end
		return true, nil
	else
		local ok, cerr = uv.fs_copyfile(src, dst, { excl = true })
		return ok ~= nil, cerr
	end
end

--- OS のゴミ箱へ安全に移動する（利用できない環境では直接削除へフォールバック）。
---@param path string
---@param use_trash boolean
---@return boolean ok, string? err
local function delete_path(path, use_trash)
	if not path_exists(path) then
		return true, nil
	end
	if use_trash then
		if vim.fn.executable("trash") == 1 then
			local res = vim.system({ "trash", path }, { text = true }):wait()
			if res.code == 0 then
				return true, nil
			end
		elseif vim.fn.executable("gio") == 1 then
			local res = vim.system({ "gio", "trash", path }, { text = true }):wait()
			if res.code == 0 then
				return true, nil
			end
		elseif vim.fn.executable("trash-put") == 1 then
			local res = vim.system({ "trash-put", path }, { text = true }):wait()
			if res.code == 0 then
				return true, nil
			end
		elseif vim.fn.has("mac") == 1 then
			-- macOS に trash CLI がない場合は ~/.Trash へ同名衝突を避けつつ退避する。
			local trash_dir = vim.fn.expand("~/.Trash")
			if vim.fn.isdirectory(trash_dir) == 1 then
				local base = vim.fn.fnamemodify(path, ":t")
				local dst = trash_dir .. "/" .. base
				if path_exists(dst) then
					dst = string.format("%s/%s-%d", trash_dir, base, uv.hrtime() % 1000000)
				end
				local ok = uv.fs_rename(path, dst)
				if ok then
					return true, nil
				end
			end
		end
	end

	local code = vim.fn.delete(path, "rf")
	if code ~= 0 then
		return false, "削除に失敗しました: " .. path
	end
	return true, nil
end

--- Move/Rename 操作群の連鎖衝突・サイクル（例: a->b, b->a）を解決して安全な実行ステップ列を返す。
---@param moves SapOp[]
---@return { src: string, dst: string, is_dir: boolean }[]
function M.resolve_move_steps(moves)
	if #moves <= 1 then
		local out = {}
		for _, m in ipairs(moves) do
			out[#out + 1] = { src = m.src_path, dst = m.dst_path, is_dir = m.is_dir }
		end
		return out
	end

	-- 浅い親から実行しつつ、同一レベル間の連鎖・循環衝突を解決する。
	local remaining = {}
	local src_map = {}
	for i, m in ipairs(moves) do
		local item = { src = m.src_path, dst = m.dst_path, is_dir = m.is_dir, idx = i }
		remaining[#remaining + 1] = item
		src_map[item.src] = item
	end

	local steps = {}
	local tmp_counter = 0

	while #remaining > 0 do
		-- 自分の dst が他の未処理アイテムの src になっていないものを探す（衝突なし）
		local progressed = false
		local next_remaining = {}
		for _, item in ipairs(remaining) do
			if not src_map[item.dst] then
				steps[#steps + 1] = { src = item.src, dst = item.dst, is_dir = item.is_dir }
				src_map[item.src] = nil
				progressed = true
			else
				next_remaining[#next_remaining + 1] = item
			end
		end

		if not progressed then
			-- サイクル（a->b, b->a）が残っているので、先頭要素を一時名へ退避してサイクルを断ち切る。
			local head = next_remaining[1]
			tmp_counter = tmp_counter + 1
			local parent = vim.fn.fnamemodify(head.src, ":h")
			local tmp_path = string.format("%s/.sap-tmp-%d-%d", parent, uv.hrtime() % 1000000, tmp_counter)
			while path_exists(tmp_path) do
				tmp_counter = tmp_counter + 1
				tmp_path = string.format("%s/.sap-tmp-%d-%d", parent, uv.hrtime() % 1000000, tmp_counter)
			end
			steps[#steps + 1] = { src = head.src, dst = tmp_path, is_dir = head.is_dir }
			src_map[head.src] = nil
			head.src = tmp_path
			src_map[tmp_path] = head
		end

		remaining = next_remaining
	end

	return steps
end

--- 破壊的操作（削除や既存ファイルへの上書き）が含まれているかを返す。
---@param ops SapOp[]
---@return boolean
function M.has_destructive_ops(ops)
	for _, op in ipairs(ops) do
		if op.type == "delete" then
			return true
		end
	end
	return false
end

--- 操作計画を安全な順序（Create -> Copy -> Move/Rename -> Delete）で実行する。
---@param ops SapOp[]
---@param opts? { delete_to_trash?: boolean, lsp_rename?: boolean }
---@return boolean ok, string[] errors
function M.execute(ops, opts)
	local cfg = config.get()
	local use_trash = opts and opts.delete_to_trash
	if use_trash == nil then
		use_trash = cfg.fs.delete_to_trash
	end
	local enable_lsp = opts and opts.lsp_rename
	if enable_lsp == nil then
		enable_lsp = cfg.fs.lsp_rename
	end

	local creates, copies, moves, deletes = {}, {}, {}, {}
	for _, op in ipairs(ops) do
		if op.type == "create" then
			creates[#creates + 1] = op
		elseif op.type == "copy" then
			copies[#copies + 1] = op
		elseif op.type == "move" or op.type == "rename" then
			moves[#moves + 1] = op
		elseif op.type == "delete" then
			deletes[#deletes + 1] = op
		end
	end

	local errors = {}

	-- 1. Create（ディレクトリを浅い順に作成してからファイルを作成）
	table.sort(creates, function(a, b)
		if a.is_dir ~= b.is_dir then
			return a.is_dir
		end
		return path_depth(a.dst_path) < path_depth(b.dst_path)
	end)
	for _, op in ipairs(creates) do
		if path_exists(op.dst_path) then
			errors[#errors + 1] = "既に存在するため作成できません: " .. op.dst_path
		elseif op.is_dir then
			vim.fn.mkdir(op.dst_path, "p")
		else
			local parent = vim.fn.fnamemodify(op.dst_path, ":h")
			vim.fn.mkdir(parent, "p")
			local fd, ferr = uv.fs_open(op.dst_path, "wx", 420)
			if not fd then
				errors[#errors + 1] = string.format("ファイル作成失敗 (%s): %s", op.dst_path, ferr or "unknown")
			else
				uv.fs_close(fd)
			end
		end
	end

	-- 2. Copy（元パスが Move で変わる前に実行する）
	for _, op in ipairs(copies) do
		local ok, cerr = copy_recursive(op.src_path, op.dst_path)
		if not ok then
			errors[#errors + 1] = cerr or ("コピー失敗: " .. op.src_path)
		end
	end

	-- 3. Move / Rename（浅い親から順に実行＋サイクル解決＋LSP 通知）
	table.sort(moves, function(a, b)
		return path_depth(a.src_path) < path_depth(b.src_path)
	end)
	if #moves > 0 and enable_lsp then
		pcall(lsp_hook.will_rename, moves)
	end

	local steps = M.resolve_move_steps(moves)
	local completed_moves = {}
	for _, step in ipairs(steps) do
		if not path_exists(step.src) then
			errors[#errors + 1] = "移動元が見つかりません: " .. step.src
		elseif path_exists(step.dst) then
			errors[#errors + 1] = "移動先が既に存在します: " .. step.dst
		else
			local parent = vim.fn.fnamemodify(step.dst, ":h")
			vim.fn.mkdir(parent, "p")
			local ok, rerr = uv.fs_rename(step.src, step.dst)
			if not ok then
				errors[#errors + 1] =
					string.format("移動失敗 (%s -> %s): %s", step.src, step.dst, rerr or "unknown")
			else
				completed_moves[#completed_moves + 1] = {
					src_path = step.src,
					dst_path = step.dst,
					is_dir = step.is_dir,
				}
			end
		end
	end

	if #completed_moves > 0 then
		lsp_hook.sync_open_buffers(moves)
		if enable_lsp then
			pcall(lsp_hook.did_rename, moves)
		end
	end

	-- 4. Delete（深い順で安全に削除。救出 Move の後なので安全）
	table.sort(deletes, function(a, b)
		return path_depth(a.src_path) > path_depth(b.src_path)
	end)
	for _, op in ipairs(deletes) do
		local ok, derr = delete_path(op.src_path, use_trash)
		if not ok then
			errors[#errors + 1] = derr or ("削除失敗: " .. op.src_path)
		end
	end

	return #errors == 0, errors
end

return M
