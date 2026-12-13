local node_mod = require("sap.tree.node")
local parser = require("sap.buffer.parser")

local M = {}

---@class SapSnapshot
---@field root_path string
---@field visible_ids table<integer, boolean>
---@field nodes_by_id table<integer, SapNode>

---@class SapOp
---@field type "create"|"rename"|"move"|"copy"|"delete"
---@field src_path? string 実行時の移動元/コピー元/削除対象パス（親移動後の補正済み）
---@field orig_src_path? string Snapshot 時点の元パス（LSP willRenameFiles / バッファ追従用）
---@field dst_path? string
---@field is_dir boolean
---@field lnum? integer
---@field id? integer

---@class SapDiffResult
---@field ops SapOp[]
---@field pending_by_line table<integer, { type: string, hint?: string }>
---@field deleted_ops SapOp[]
---@field errors string[]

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

--- パス深さ（`/` の数）を返す。
---@param path string
---@return integer
local function path_depth(path)
	local _, count = path:gsub("/", "")
	return count
end

--- 親ディレクトリ表示用の短縮ラベルを返す（ルート `/` 時の nil 連結を防ぐ）。
---@param parent_path string
---@return string
local function format_parent_label(parent_path)
	if parent_path == "/" then
		return "/"
	end
	local tail = parent_path:match("([^/]+)$")
	return (tail or parent_path) .. "/"
end

--- 移動済み親ディレクトリ群を反映した後の期待パスを返す。
---@param orig_path string
---@param moved_dirs { src: string, dst: string, id: integer }[]
---@param self_id? integer
---@return string
local function resolve_after_parent_moves(orig_path, moved_dirs, self_id)
	for _, md in ipairs(moved_dirs) do
		if md.id ~= self_id and is_descendant(orig_path, md.src) then
			return md.dst .. orig_path:sub(#md.src + 1)
		end
	end
	return orig_path
end

--- Snapshot と現在バッファ行群の差分から操作計画と行ごとの Pending 情報を算出する。
---@param snapshot SapSnapshot
---@param lines string[]
---@param indent_width integer
---@return SapDiffResult
function M.compute(snapshot, lines, indent_width)
	local entries, errors =
		parser.parse(lines, snapshot.root_path, indent_width, { nodes_by_id = snapshot.nodes_by_id })
	local ops = {}
	local deleted_ops = {}
	local pending_by_line = {}

	-- ID ごとに出現エントリをグループ化（yy->p による Copy を検出するため）
	local by_id = {}
	local new_entries = {}
	for _, entry in ipairs(entries) do
		if entry.id and snapshot.nodes_by_id[entry.id] then
			local list = by_id[entry.id]
			if not list then
				list = {}
				by_id[entry.id] = list
			end
			list[#list + 1] = entry
		else
			new_entries[#new_entries + 1] = entry
		end
	end

	-- 1. Create（ID なしの新規行）
	for _, entry in ipairs(new_entries) do
		ops[#ops + 1] = {
			type = "create",
			dst_path = entry.target_path,
			is_dir = entry.is_dir,
			lnum = entry.lnum,
		}
		pending_by_line[entry.lnum] = {
			type = "create",
			hint = entry.is_dir and "+ new dir" or "+ new",
		}
	end

	-- 2. 既存 ID の分類（Keep / Rename / Move / Copy）
	local moved_dirs = {} -- { { src = string, dst = string, id = integer } }
	local copied_dirs = {} -- { { src = string, dst = string, id = integer } }
	local raw_moves = {} -- { entry = SapParsedEntry, node = SapNode }
	local copies = {} -- { entry = SapParsedEntry, node = SapNode }
	local present_ids = {}

	for id, list in pairs(by_id) do
		present_ids[id] = true
		local node = snapshot.nodes_by_id[id]
		local orig_path = node.path

		-- 元パスと一致する行があれば原本として扱い、残りを Copy にする。
		local keep_idx = nil
		for i, entry in ipairs(list) do
			if entry.target_path == orig_path then
				keep_idx = i
				break
			end
		end

		if keep_idx then
			for i, entry in ipairs(list) do
				if i ~= keep_idx then
					copies[#copies + 1] = { entry = entry, node = node }
					if node_mod.is_dir(node) then
						copied_dirs[#copied_dirs + 1] = { src = orig_path, dst = entry.target_path, id = id }
					end
				end
			end
		else
			-- 元パスと一致する行がない場合は 1 つ目を Move/Rename、2 つ目以降を Copy とする。
			raw_moves[#raw_moves + 1] = { entry = list[1], node = node }
			if node_mod.is_dir(node) then
				moved_dirs[#moved_dirs + 1] = { src = orig_path, dst = list[1].target_path, id = id }
			end
			for i = 2, #list do
				copies[#copies + 1] = { entry = list[i], node = node }
				if node_mod.is_dir(node) then
					copied_dirs[#copied_dirs + 1] = { src = orig_path, dst = list[i].target_path, id = id }
				end
			end
		end
	end

	-- 移動/コピー済み親ディレクトリを深い順に並べて、最深の祖先を見つけやすくする。
	table.sort(moved_dirs, function(a, b)
		return #a.src > #b.src
	end)
	table.sort(copied_dirs, function(a, b)
		return #a.src > #b.src
	end)

	-- 浅い親から順に Move することで、親移動後の実パス（expected_src）から子自身の移動を安全に実行できる。
	table.sort(raw_moves, function(a, b)
		return path_depth(a.node.path) < path_depth(b.node.path)
	end)

	for _, item in ipairs(raw_moves) do
		local node = item.node
		local entry = item.entry
		local orig_path = node.path
		local target_path = entry.target_path
		local expected_src = resolve_after_parent_moves(orig_path, moved_dirs, node.id)

		if target_path ~= expected_src then
			local orig_parent = vim.fn.fnamemodify(expected_src, ":h")
			local new_parent = vim.fn.fnamemodify(target_path, ":h")
			local op_type = (orig_parent == new_parent) and "rename" or "move"
			ops[#ops + 1] = {
				type = op_type,
				src_path = expected_src,
				orig_src_path = orig_path,
				dst_path = target_path,
				is_dir = node_mod.is_dir(node),
				lnum = entry.lnum,
				id = node.id,
			}
			pending_by_line[entry.lnum] = {
				type = op_type,
				hint = op_type == "rename" and ("← " .. node.name)
					or ("→ " .. format_parent_label(entry.parent_path)),
			}
		end
	end

	-- 親移動後に実行される post_copies が正しい移動元パスを参照できるよう、各 ID の移動先も記録する。
	local moved_by_id = {}
	for _, item in ipairs(raw_moves) do
		moved_by_id[item.node.id] = item.entry.target_path
	end

	-- Copy 操作: 親ディレクトリの再帰コピーが自動的に同じパスを生成する子は重複コピーしない。
	for _, item in ipairs(copies) do
		local node = item.node
		local entry = item.entry
		local orig_path = node.path
		local covered_by_parent_copy = false
		for _, cd in ipairs(copied_dirs) do
			if cd.id ~= node.id and is_descendant(orig_path, cd.src) then
				local expected_copy_dst = cd.dst .. orig_path:sub(#cd.src + 1)
				if entry.target_path == expected_copy_dst then
					covered_by_parent_copy = true
					break
				end
			end
		end

		if not covered_by_parent_copy then
			local post_src = moved_by_id[node.id] or resolve_after_parent_moves(orig_path, moved_dirs, node.id)
			ops[#ops + 1] = {
				type = "copy",
				src_path = orig_path,
				post_src_path = post_src,
				orig_src_path = orig_path,
				dst_path = entry.target_path,
				is_dir = node_mod.is_dir(node),
				lnum = entry.lnum,
				id = node.id,
			}
			pending_by_line[entry.lnum] = {
				type = "copy",
				hint = "⎘ copy of " .. node.name,
			}
		end
	end

	-- 3. Delete（表示中 visible_ids にあったのに消えた ID のみ削除対象。非表示ノードは保護する）
	local raw_deletes = {}
	for id, is_visible in pairs(snapshot.visible_ids) do
		if is_visible and not present_ids[id] then
			local node = snapshot.nodes_by_id[id]
			if node then
				raw_deletes[#raw_deletes + 1] = node
			end
		end
	end

	-- 浅い順に並べ、親ディレクトリ自体が削除対象なら子孫の冗長な Delete を省く。
	table.sort(raw_deletes, function(a, b)
		return path_depth(a.path) < path_depth(b.path)
	end)

	local deleted_dir_paths = {}
	for _, node in ipairs(raw_deletes) do
		local covered_by_parent = false
		for _, dp in ipairs(deleted_dir_paths) do
			if is_descendant(node.path, dp) then
				covered_by_parent = true
				break
			end
		end
		if not covered_by_parent then
			-- 親ディレクトリが改名・移動されている場合、削除対象も移動後の実パスへ補正する。
			local effective_delete_path = resolve_after_parent_moves(node.path, moved_dirs, node.id)
			local op = {
				type = "delete",
				src_path = effective_delete_path,
				orig_src_path = node.path,
				is_dir = node_mod.is_dir(node),
				id = node.id,
			}
			ops[#ops + 1] = op
			deleted_ops[#deleted_ops + 1] = op
			if node_mod.is_dir(node) then
				deleted_dir_paths[#deleted_dir_paths + 1] = node.path
			end
		end
	end

	return {
		ops = ops,
		pending_by_line = pending_by_line,
		deleted_ops = deleted_ops,
		errors = errors,
	}
end

return M
