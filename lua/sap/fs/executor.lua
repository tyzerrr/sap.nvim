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

--- `path` が `ancestor` の厳密な子孫かを判定する。
---@param path string
---@param ancestor string
---@return boolean
local function is_descendant(path, ancestor)
	if ancestor == "/" then
		return path ~= "/" and path:sub(1, 1) == "/"
	end
	local prefix = ancestor .. "/"
	return #path > #prefix and path:sub(1, #prefix) == prefix
end

--- パスが存在するか（壊れたシンボリックリンクも含む）を返す。
---@param path string
---@return boolean
local function path_exists(path)
	return uv.fs_lstat(path) ~= nil
end

--- mkdir -p を安全に実行し、失敗時はエラー文字列を返す。
---@param dir string
---@return boolean ok, string? err
local function safe_mkdir(dir)
	local ok, res = pcall(vim.fn.mkdir, dir, "p")
	if not ok then
		return false, string.format("ディレクトリ作成失敗 (%s): %s", dir, tostring(res))
	end
	if res == 0 and vim.fn.isdirectory(dir) ~= 1 then
		return false, "ディレクトリ作成失敗: " .. dir
	end
	return true, nil
end

--- 大文字小文字を区別しない FS（APFS 等）上で、同一エントリの表記変更（foo -> Foo）かを判定する。
---@param src string
---@param dst string
---@return boolean
local function is_case_only_same_entry(src, dst)
	if src == dst or src:lower() ~= dst:lower() then
		return false
	end
	local s_stat = uv.fs_lstat(src)
	local d_stat = uv.fs_lstat(dst)
	if not s_stat or not d_stat then
		return false
	end
	return s_stat.dev == d_stat.dev and s_stat.ino == d_stat.ino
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

	-- 元ディレクトリ自身またはその配下への再帰コピーは無限増殖になるため、作成前に拒否する。
	if lstat.type == "directory" then
		local real_src = uv.fs_realpath(src) or src
		local dst_parent = vim.fn.fnamemodify(dst, ":h")
		local real_dst_parent = uv.fs_realpath(dst_parent) or dst_parent
		local check_dst = real_dst_parent .. "/" .. vim.fn.fnamemodify(dst, ":t")
		if dst == src or is_descendant(dst, src) or check_dst == real_src or is_descendant(check_dst, real_src) then
			return false, "元ディレクトリ配下への再帰コピーはできません: " .. dst
		end
	end

	local parent = vim.fn.fnamemodify(dst, ":h")
	local mok, merr = safe_mkdir(parent)
	if not mok then
		return false, merr
	end

	if lstat.type == "link" then
		local target, rerr = uv.fs_readlink(src)
		if not target then
			return false, rerr
		end
		local ok, serr = uv.fs_symlink(target, dst)
		return ok ~= nil, serr
	elseif lstat.type == "directory" then
		local dok, derr = safe_mkdir(dst)
		if not dok then
			return false, derr
		end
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

--- OS のゴミ箱へ安全に移動する。
--- 利用可能なゴミ箱バックエンドが実行失敗した場合は、無断で完全削除せずエラーを返してファイルを残す。
---@param path string
---@param use_trash boolean
---@return boolean ok, string? err
local function delete_path(path, use_trash)
	if not path_exists(path) then
		return true, nil
	end
	if use_trash then
		local trash_cmd = nil
		if vim.fn.executable("trash") == 1 then
			trash_cmd = { "trash", path }
		elseif vim.fn.executable("gio") == 1 then
			trash_cmd = { "gio", "trash", path }
		elseif vim.fn.executable("trash-put") == 1 then
			trash_cmd = { "trash-put", path }
		end

		if trash_cmd then
			local ok, res = pcall(function()
				return vim.system(trash_cmd, { text = true }):wait(5000)
			end)
			if ok and res and res.code == 0 then
				return true, nil
			end
			local detail = (ok and res and (res.stderr or ("exit " .. tostring(res.code)))) or tostring(res)
			return false, string.format("ゴミ箱への移動に失敗しました (%s): %s", path, detail)
		end

		if vim.fn.has("mac") == 1 then
			local trash_dir = vim.fn.expand("~/.Trash")
			if vim.fn.isdirectory(trash_dir) == 1 then
				local base = vim.fn.fnamemodify(path, ":t")
				local dst = trash_dir .. "/" .. base
				if path_exists(dst) then
					dst = string.format("%s/%s-%d", trash_dir, base, uv.hrtime() % 1000000)
				end
				local ok, rerr = uv.fs_rename(path, dst)
				if ok then
					return true, nil
				end
				return false, string.format("~/.Trash への移動に失敗しました (%s): %s", path, tostring(rerr))
			end
		end
	end

	local code = vim.fn.delete(path, "rf")
	if code ~= 0 then
		return false, "削除に失敗しました: " .. path
	end
	return true, nil
end

--- Move/Rename 操作群の連鎖衝突・サイクル（例: a->b, b->a）および親子依存を解決して安全な実行ステップ列を返す。
---@param moves SapOp[]
---@return { src: string, dst: string, is_dir: boolean, logical_idx?: integer, is_stage?: boolean }[]
function M.resolve_move_steps(moves)
	if #moves == 0 then
		return {}
	end

	local remaining = {}
	local src_map = {}
	for i, m in ipairs(moves) do
		local item = { src = m.src_path, dst = m.dst_path, is_dir = m.is_dir, logical_idx = i }
		remaining[#remaining + 1] = item
		src_map[item.src] = item
	end

	local steps = {}
	local tmp_counter = 0

	---@param candidate table
	---@return boolean
	local function is_blocked(candidate)
		-- 1. 自分の移動先が他の未処理 Move の移動元と衝突している
		if src_map[candidate.dst] and src_map[candidate.dst] ~= candidate then
			return true
		end
		-- 2. 自分の移動元が他の未処理 Move の移動先ディレクトリの配下にある（循環親の到着待ち）
		for _, other in ipairs(remaining) do
			if other ~= candidate and other.is_dir and is_descendant(candidate.src, other.dst) then
				return true
			end
		end
		return false
	end

	while #remaining > 0 do
		local progressed = false
		local next_remaining = {}
		for _, item in ipairs(remaining) do
			if not is_blocked(item) then
				steps[#steps + 1] = {
					src = item.src,
					dst = item.dst,
					is_dir = item.is_dir,
					logical_idx = item.logical_idx,
					is_stage = false,
				}
				src_map[item.src] = nil
				progressed = true
			else
				next_remaining[#next_remaining + 1] = item
			end
		end

		if not progressed then
			-- サイクルが残っている場合は最も浅い要素を一時名へ退避してサイクルを断ち切る。
			table.sort(next_remaining, function(a, b)
				return path_depth(a.src) < path_depth(b.src)
			end)
			local head = next_remaining[1]
			tmp_counter = tmp_counter + 1
			local parent = vim.fn.fnamemodify(head.src, ":h")
			local tmp_path = string.format("%s/.sap-tmp-%d-%d", parent, uv.hrtime() % 1000000, tmp_counter)
			while path_exists(tmp_path) do
				tmp_counter = tmp_counter + 1
				tmp_path = string.format("%s/.sap-tmp-%d-%d", parent, uv.hrtime() % 1000000, tmp_counter)
			end
			steps[#steps + 1] = {
				src = head.src,
				dst = tmp_path,
				is_dir = head.is_dir,
				logical_idx = head.logical_idx,
				is_stage = true,
			}
			src_map[head.src] = nil
			head.src = tmp_path
			src_map[tmp_path] = head
		end

		remaining = next_remaining
	end

	return steps
end

--- 破壊的操作（削除）が含まれているかを返す。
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

--- 操作計画を安全な順序で実行する。
--- 親移動先に依存する Create / Copy は親の到着後に実行し、失敗した救出 Move の親は削除しない。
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

	local moved_dir_dsts = {}
	local move_srcs = {}
	for _, m in ipairs(moves) do
		move_srcs[#move_srcs + 1] = m.src_path
		if m.orig_src_path and m.orig_src_path ~= m.src_path then
			move_srcs[#move_srcs + 1] = m.orig_src_path
		end
		if m.is_dir then
			moved_dir_dsts[#moved_dir_dsts + 1] = m.dst_path
		end
	end

	local function depends_on_move(dst)
		for _, md in ipairs(moved_dir_dsts) do
			if dst == md or is_descendant(dst, md) then
				return true
			end
		end
		for _, ms in ipairs(move_srcs) do
			if dst == ms or is_descendant(dst, ms) then
				return true
			end
		end
		return false
	end

	local function collides_with_delete(dst)
		for _, d in ipairs(deletes) do
			if dst == d.src_path or (d.is_dir and is_descendant(dst, d.src_path)) then
				return true
			end
		end
		return false
	end

	local pre_creates, post_creates, post_delete_creates = {}, {}, {}
	for _, op in ipairs(creates) do
		if collides_with_delete(op.dst_path) then
			post_delete_creates[#post_delete_creates + 1] = op
		elseif depends_on_move(op.dst_path) then
			post_creates[#post_creates + 1] = op
		else
			pre_creates[#pre_creates + 1] = op
		end
	end

	local pre_copies, post_copies, post_delete_copies = {}, {}, {}
	for _, op in ipairs(copies) do
		if collides_with_delete(op.dst_path) then
			post_delete_copies[#post_delete_copies + 1] = op
		elseif depends_on_move(op.dst_path) then
			post_copies[#post_copies + 1] = op
		else
			pre_copies[#pre_copies + 1] = op
		end
	end

	local errors = {}

	local function run_creates(list)
		table.sort(list, function(a, b)
			if a.is_dir ~= b.is_dir then
				return a.is_dir
			end
			return path_depth(a.dst_path) < path_depth(b.dst_path)
		end)
		for _, op in ipairs(list) do
			if path_exists(op.dst_path) then
				errors[#errors + 1] = "既に存在するため作成できません: " .. op.dst_path
			elseif op.is_dir then
				local mok, merr = safe_mkdir(op.dst_path)
				if not mok then
					errors[#errors + 1] = merr
				end
			else
				local parent = vim.fn.fnamemodify(op.dst_path, ":h")
				local mok, merr = safe_mkdir(parent)
				if not mok then
					errors[#errors + 1] = merr
				else
					local fd, ferr = uv.fs_open(op.dst_path, "wx", 420)
					if not fd then
						errors[#errors + 1] =
							string.format("ファイル作成失敗 (%s): %s", op.dst_path, ferr or "unknown")
					else
						uv.fs_close(fd)
					end
				end
			end
		end
	end

	-- 1. 親移動・削除に依存しない Create / Copy を先に実行
	run_creates(pre_creates)
	for _, op in ipairs(pre_copies) do
		local ok, cerr = copy_recursive(op.src_path, op.dst_path)
		if not ok then
			errors[#errors + 1] = cerr or ("コピー失敗: " .. op.src_path)
		end
	end

	-- 移動先と衝突する削除対象（例: a.lua を削除して b.lua -> a.lua にリネーム）を一時名へ退避し、
	-- 移動が成功した場合のみ Step 4 で削除、失敗した場合は元の場所へ復元できるようにする。
	local staged_deletes = {} -- delete_op -> stage_path
	local del_stage_seq = 0
	for _, d in ipairs(deletes) do
		local collides_with_move_dst = false
		for _, m in ipairs(moves) do
			if m.dst_path == d.src_path or (d.is_dir and is_descendant(m.dst_path, d.src_path)) then
				collides_with_move_dst = true
				break
			end
		end
		if collides_with_move_dst and path_exists(d.src_path) then
			local parent = vim.fn.fnamemodify(d.src_path, ":h")
			del_stage_seq = del_stage_seq + 1
			local stage_path = string.format("%s/.sap-del-%d-%d", parent, uv.hrtime() % 1000000, del_stage_seq)
			while path_exists(stage_path) do
				del_stage_seq = del_stage_seq + 1
				stage_path = string.format("%s/.sap-del-%d-%d", parent, uv.hrtime() % 1000000, del_stage_seq)
			end
			local ok_s, err_s = uv.fs_rename(d.src_path, stage_path)
			if ok_s then
				staged_deletes[d] = stage_path
				-- 削除予定ディレクトリ配下から救出される Move があれば、退避先パスへ追従させる。
				if d.is_dir then
					for _, m in ipairs(moves) do
						if is_descendant(m.src_path, d.src_path) then
							m.src_path = stage_path .. m.src_path:sub(#d.src_path + 1)
						end
					end
				end
			else
				errors[#errors + 1] = string.format("削除対象の退避失敗 (%s): %s", d.src_path, tostring(err_s))
			end
		end
	end

	-- 2. Move / Rename（浅い親から順に実行＋サイクル・親依存解決＋大文字小文字表記変更＋LSP 通知）
	table.sort(moves, function(a, b)
		return path_depth(a.src_path) < path_depth(b.src_path)
	end)
	if #moves > 0 and enable_lsp then
		pcall(lsp_hook.will_rename, moves)
	end

	local steps = M.resolve_move_steps(moves)
	local completed_logical = {}
	local failed_move_srcs = {}
	local failed_move_dsts = {}
	local case_tmp_seq = 0

	for _, step in ipairs(steps) do
		local orig_move = moves[step.logical_idx]
		if not path_exists(step.src) then
			errors[#errors + 1] = "移動元が見つかりません: " .. step.src
			if orig_move then
				failed_move_srcs[#failed_move_srcs + 1] = orig_move.orig_src_path or orig_move.src_path
				failed_move_dsts[orig_move.dst_path] = true
			end
		elseif path_exists(step.dst) and not is_case_only_same_entry(step.src, step.dst) then
			errors[#errors + 1] = "移動先が既に存在します: " .. step.dst
			if orig_move then
				failed_move_srcs[#failed_move_srcs + 1] = orig_move.orig_src_path or orig_move.src_path
				failed_move_dsts[orig_move.dst_path] = true
			end
		else
			local parent = vim.fn.fnamemodify(step.dst, ":h")
			local mok, merr = safe_mkdir(parent)
			if not mok then
				errors[#errors + 1] = merr
				if orig_move then
					failed_move_srcs[#failed_move_srcs + 1] = orig_move.orig_src_path or orig_move.src_path
					failed_move_dsts[orig_move.dst_path] = true
				end
			else
				local ok, rerr
				if path_exists(step.dst) and is_case_only_same_entry(step.src, step.dst) then
					-- 大文字小文字非区別 FS では一度一時名を経由して表記変更を確定させる。
					case_tmp_seq = case_tmp_seq + 1
					local tmp_case = string.format("%s/.sap-case-%d-%d", parent, uv.hrtime() % 1000000, case_tmp_seq)
					local ok1, err1 = uv.fs_rename(step.src, tmp_case)
					if ok1 then
						ok, rerr = uv.fs_rename(tmp_case, step.dst)
						if not ok then
							pcall(uv.fs_rename, tmp_case, step.src)
						end
					else
						ok, rerr = false, err1
					end
				else
					ok, rerr = uv.fs_rename(step.src, step.dst)
				end

				if not ok then
					errors[#errors + 1] =
						string.format("移動失敗 (%s -> %s): %s", step.src, step.dst, rerr or "unknown")
					if orig_move then
						failed_move_srcs[#failed_move_srcs + 1] = orig_move.orig_src_path or orig_move.src_path
						failed_move_dsts[orig_move.dst_path] = true
					end
				elseif not step.is_stage and orig_move then
					completed_logical[#completed_logical + 1] = orig_move
				end
			end
		end
	end

	if #completed_logical > 0 then
		local buf_errs = lsp_hook.sync_open_buffers(completed_logical)
		for _, be in ipairs(buf_errs) do
			errors[#errors + 1] = be
		end
		if enable_lsp then
			pcall(lsp_hook.did_rename, completed_logical)
		end
	end

	-- 3. 親移動の到着後に実行する Create / Copy（移動後の src パスを参照する）
	run_creates(post_creates)
	for _, op in ipairs(post_copies) do
		local copy_src = op.post_src_path or op.src_path
		local ok, cerr = copy_recursive(copy_src, op.dst_path)
		if not ok then
			errors[#errors + 1] = cerr or ("コピー失敗: " .. copy_src)
		end
	end

	-- 4. Delete（深い順で安全に削除。救出失敗した子を含む親や、衝突で移動失敗した移動先は保護・復元する）
	table.sort(deletes, function(a, b)
		return path_depth(a.src_path) > path_depth(b.src_path)
	end)
	for _, op in ipairs(deletes) do
		local stage_path = staged_deletes[op]
		local actual_path = stage_path or op.src_path
		local blocked_by_failed_rescue = false
		if op.is_dir then
			local check_root = op.orig_src_path or op.src_path
			for _, fsrc in ipairs(failed_move_srcs) do
				if is_descendant(fsrc, check_root) then
					blocked_by_failed_rescue = true
					break
				end
			end
		end

		if blocked_by_failed_rescue then
			if stage_path and not path_exists(op.src_path) then
				pcall(uv.fs_rename, stage_path, op.src_path)
			end
			errors[#errors + 1] = "配下ファイルの救出に失敗したためディレクトリ削除を中止しました: "
				.. op.src_path
		elseif failed_move_dsts[op.src_path] then
			if stage_path and not path_exists(op.src_path) then
				pcall(uv.fs_rename, stage_path, op.src_path)
			end
			errors[#errors + 1] = "衝突により移動が失敗したため削除を中止しました: "
				.. op.src_path
		else
			local ok, derr = delete_path(actual_path, use_trash)
			if not ok then
				errors[#errors + 1] = derr or ("削除失敗: " .. op.src_path)
			end
		end
	end

	-- 5. 削除対象と同一パスへ新規作成・コピーする操作は削除完了後に実行する
	run_creates(post_delete_creates)
	for _, op in ipairs(post_delete_copies) do
		local copy_src = op.post_src_path or op.src_path
		local ok, cerr = copy_recursive(copy_src, op.dst_path)
		if not ok then
			errors[#errors + 1] = cerr or ("コピー失敗: " .. copy_src)
		end
	end

	return #errors == 0, errors
end

return M
