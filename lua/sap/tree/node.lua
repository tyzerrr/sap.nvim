local M = {}

---@class SapNode
---@field id integer
---@field name string
---@field path string
---@field type "directory"|"file"|"link"
---@field link_target_type? "directory"|"file"
---@field parent? SapNode
---@field children? SapNode[]
---@field expanded boolean
---@field loaded boolean
---@field depth integer

---@class SapRow
---@field node SapNode
---@field depth integer
---@field is_last boolean
---@field ancestor_has_next boolean[]
---@field is_match? boolean
---@field match_positions? integer[] -- node.name 内の 1-based バイト位置

---@class SapTree
---@field root_path string
---@field root SapNode
---@field by_id table<integer, SapNode>
---@field by_path table<string, SapNode>
---@field next_id integer
local SapTree = {}
SapTree.__index = SapTree

--- パス区切りを正規化し、ルート以外の末尾 `/` を取り除く。
--- POSIX では `\` がファイル名として有効なため、Windows のみ `\` を `/` に変換する。
---@param path string
---@return string
function M.normalize_path(path)
	local p = vim.fn.has("win32") == 1 and path:gsub("\\", "/") or path
	p = p:gsub("/+", "/")
	if #p > 1 and p:sub(-1) == "/" then
		p = p:sub(1, -2)
	end
	return p
end

--- パスを結合する。
---@param base string
---@param name string
---@return string
function M.join_path(base, name)
	if base == "/" then
		return "/" .. name
	end
	return base .. "/" .. name
end

--- ノードがディレクトリ（またはディレクトリへのシンボリックリンク）かを返す。
---@param node SapNode
---@return boolean
function M.is_dir(node)
	return node.type == "directory" or node.link_target_type == "directory"
end

--- 隠しファイル/ディレクトリかを判定する。
---@param name string
---@return boolean
function M.is_hidden(name)
	return name:sub(1, 1) == "."
end

--- ディレクトリ優先・大文字小文字無視の自然な名前順でソート比較する。
---@param a SapNode
---@param b SapNode
---@return boolean
local function sort_nodes(a, b)
	local a_dir = M.is_dir(a)
	local b_dir = M.is_dir(b)
	if a_dir ~= b_dir then
		return a_dir
	end
	local al = a.name:lower()
	local bl = b.name:lower()
	if al ~= bl then
		return al < bl
	end
	return a.name < b.name
end

---@param root_path string
---@return SapTree
function M.new(root_path)
	local norm = M.normalize_path(root_path)
	local self = setmetatable({
		root_path = norm,
		by_id = {},
		by_path = {},
		next_id = 1,
	}, SapTree)

	local root_name = norm == "/" and "/" or (norm:match("([^/]+)$") or norm)
	local root = {
		id = 0,
		name = root_name,
		path = norm,
		type = "directory",
		parent = nil,
		children = nil,
		expanded = true,
		loaded = false,
		depth = 0,
	}
	self.root = root
	self.by_path[norm] = root
	return self
end

--- 指定パスに対応するノードを取得または生成する。既存パスなら ID と展開状態を維持する。
---@param parent SapNode
---@param name string
---@param entry_type "directory"|"file"|"link"
---@param link_target_type? "directory"|"file"
---@return SapNode
function SapTree:ensure_node(parent, name, entry_type, link_target_type)
	local full_path = M.join_path(parent.path, name)
	local existing = self.by_path[full_path]
	if existing then
		local was_dir = M.is_dir(existing)
		local will_be_dir = entry_type == "directory" or link_target_type == "directory"
		-- directory から非 directory へ型が変わった場合、古い子孫キャッシュが残らないよう破棄する。
		if was_dir and not will_be_dir then
			if existing.children then
				for _, child in ipairs(existing.children) do
					self:_unregister_subtree(child)
				end
			end
			existing.children = nil
			existing.loaded = false
			existing.expanded = false
		end
		existing.name = name
		existing.type = entry_type
		existing.link_target_type = link_target_type
		existing.parent = parent
		existing.depth = parent.depth + 1
		return existing
	end

	local id = self.next_id
	self.next_id = id + 1
	---@type SapNode
	local node = {
		id = id,
		name = name,
		path = full_path,
		type = entry_type,
		link_target_type = link_target_type,
		parent = parent,
		children = nil,
		expanded = false,
		loaded = false,
		depth = parent.depth + 1,
	}
	self.by_id[id] = node
	self.by_path[full_path] = node
	return node
end

--- ノード配下の子孫を索引から再帰的に除去する。
---@param node SapNode
function SapTree:_unregister_subtree(node)
	if node.children then
		for _, child in ipairs(node.children) do
			self:_unregister_subtree(child)
		end
	end
	self.by_path[node.path] = nil
	self.by_id[node.id] = nil
end

--- ディレクトリノードの子一覧を更新し、消えたノードを索引から取り除く。
---@param dir_node SapNode
---@param entries { name: string, type: "directory"|"file"|"link", link_target_type?: "directory"|"file" }[]
function SapTree:set_children(dir_node, entries)
	local seen = {}
	local children = {}
	for _, entry in ipairs(entries) do
		local child = self:ensure_node(dir_node, entry.name, entry.type, entry.link_target_type)
		seen[child.path] = true
		children[#children + 1] = child
	end

	if dir_node.children then
		for _, old_child in ipairs(dir_node.children) do
			if not seen[old_child.path] then
				self:_unregister_subtree(old_child)
			end
		end
	end

	table.sort(children, sort_nodes)
	dir_node.children = children
	dir_node.loaded = true
end

--- 展開済みツリーを DFS で平坦化し、描画用の行リストを返す。
---@param opts? { show_hidden?: boolean }
---@return SapRow[]
function SapTree:visible_rows(opts)
	local show_hidden = opts and opts.show_hidden or false
	local rows = {}

	---@param dir SapNode
	---@param ancestor_has_next boolean[]
	local function walk(dir, ancestor_has_next)
		if not dir.children then
			return
		end
		local filtered = {}
		for _, child in ipairs(dir.children) do
			if show_hidden or not M.is_hidden(child.name) then
				filtered[#filtered + 1] = child
			end
		end

		local count = #filtered
		for i, child in ipairs(filtered) do
			local is_last = (i == count)
			local copy_ancestors = {}
			for j = 1, #ancestor_has_next do
				copy_ancestors[j] = ancestor_has_next[j]
			end
			rows[#rows + 1] = {
				node = child,
				depth = child.depth,
				is_last = is_last,
				ancestor_has_next = copy_ancestors,
			}
			if M.is_dir(child) and child.expanded and child.children then
				local next_ancestors = {}
				for j = 1, #ancestor_has_next do
					next_ancestors[j] = ancestor_has_next[j]
				end
				next_ancestors[#next_ancestors + 1] = not is_last
				walk(child, next_ancestors)
			end
		end
	end

	walk(self.root, {})
	return rows
end

--- 検索マッチ結果から祖先ディレクトリを補完し、スリムツリー行リストを構築する。
--- スコアの高いファイルを含む枝が上位に並ぶよう並べ替える。
---@param matches { rel_path: string, is_dir?: boolean, score: number, positions?: integer[] }[]
---@return SapRow[]
function SapTree:build_filtered_rows(matches)
	-- 仮想フィルタ木（元ツリーの展開状態を壊さないため別テーブルで親子を構築する）
	---@class SapFilterNode
	---@field node SapNode
	---@field children SapFilterNode[]
	---@field children_map table<string, SapFilterNode>
	---@field best_score number
	---@field is_match boolean
	---@field match_positions? integer[]

	local vroot = {
		node = self.root,
		children = {},
		children_map = {},
		best_score = -math.huge,
		is_match = false,
	}

	for _, m in ipairs(matches) do
		local rel = M.normalize_path(m.rel_path)
		if rel ~= "" and rel ~= "." then
			local parts = vim.split(rel, "/", { plain = true, trimempty = true })
			local cur_v = vroot
			local cur_node = self.root
			local offset = 0

			for idx, part in ipairs(parts) do
				local is_leaf = (idx == #parts)
				local full_path = M.join_path(cur_node.path, part)
				-- 既にスキャン済みのノード（シンボリックリンク種別等）は上書きせず再利用する。
				local child_node = self.by_path[full_path]
				if not child_node then
					local entry_type = (not is_leaf or m.is_dir) and "directory" or "file"
					child_node = self:ensure_node(cur_node, part, entry_type)
				end

				local child_v = cur_v.children_map[part]
				if not child_v then
					child_v = {
						node = child_node,
						children = {},
						children_map = {},
						best_score = -math.huge,
						is_match = false,
					}
					cur_v.children_map[part] = child_v
					cur_v.children[#cur_v.children + 1] = child_v
				end

				if m.score > child_v.best_score then
					child_v.best_score = m.score
				end

				-- rel_path 内のマッチ位置のうち、このセグメントに属する位置を 1-based ローカル位置へ変換
				if m.positions and #m.positions > 0 then
					local seg_start = offset + 1
					local seg_end = offset + #part
					local local_pos = nil
					for _, pos in ipairs(m.positions) do
						if pos >= seg_start and pos <= seg_end then
							local_pos = local_pos or {}
							local_pos[#local_pos + 1] = pos - offset
						end
					end
					if local_pos then
						child_v.match_positions = local_pos
					end
				end

				if is_leaf then
					child_v.is_match = true
				end

				offset = offset + #part + 1
				cur_v = child_v
				cur_node = child_node
			end
		end
	end

	local function sort_vchildren(a, b)
		if a.best_score ~= b.best_score then
			return a.best_score > b.best_score
		end
		return sort_nodes(a.node, b.node)
	end

	local rows = {}
	---@param vnode SapFilterNode
	---@param ancestor_has_next boolean[]
	local function walk_v(vnode, ancestor_has_next)
		table.sort(vnode.children, sort_vchildren)
		local count = #vnode.children
		for i, child_v in ipairs(vnode.children) do
			local is_last = (i == count)
			local copy_ancestors = {}
			for j = 1, #ancestor_has_next do
				copy_ancestors[j] = ancestor_has_next[j]
			end
			rows[#rows + 1] = {
				node = child_v.node,
				depth = child_v.node.depth,
				is_last = is_last,
				ancestor_has_next = copy_ancestors,
				is_match = child_v.is_match,
				match_positions = child_v.match_positions,
			}
			if #child_v.children > 0 then
				local next_ancestors = {}
				for j = 1, #ancestor_has_next do
					next_ancestors[j] = ancestor_has_next[j]
				end
				next_ancestors[#next_ancestors + 1] = not is_last
				walk_v(child_v, next_ancestors)
			end
		end
	end

	walk_v(vroot, {})
	return rows
end

return M
