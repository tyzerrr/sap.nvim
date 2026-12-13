local node_mod = require("sap.tree.node")
local render = require("sap.buffer.render")

local M = {}

---@class SapParsedEntry
---@field lnum integer 1-based 行番号
---@field id? integer Conceal ID（新規行は nil）
---@field name string 末尾 `/` を除いたベース名または相対サブパス
---@field is_dir boolean
---@field depth integer 1-based 階層深さ
---@field parent_path string
---@field target_path string

--- ファイル名/相対パスに危険なセグメントが含まれていないか検証する。
---@param raw_name string
---@return string? err
local function validate_name(raw_name)
	if raw_name == "" then
		return "ファイル名が空です"
	end
	if raw_name:sub(1, 1) == "/" then
		return "絶対パスは指定できません: " .. raw_name
	end
	local parts = vim.split(raw_name, "/", { plain = true, trimempty = true })
	if #parts == 0 then
		return "無効なファイル名です: " .. raw_name
	end
	for _, p in ipairs(parts) do
		if p == "." or p == ".." then
			return "相対参照 (., ..) は使用できません: " .. raw_name
		end
		if p:find("%z") then
			return "NUL 文字は使用できません"
		end
	end
	return nil
end

--- バッファ行配列を解析し、インデント階層と Conceal ID から編集後ツリーエントリ群を構築する。
---@param lines string[]
---@param root_path string
---@param indent_width integer
---@param opts? { nodes_by_id?: table<integer, SapNode> }
---@return SapParsedEntry[] entries, string[] errors
function M.parse(lines, root_path, indent_width, opts)
	local norm_root = node_mod.normalize_path(root_path)
	local step = math.max(1, indent_width or 2)
	local nodes_by_id = opts and opts.nodes_by_id or nil
	local entries = {}
	local errors = {}
	local seen_targets = {}

	-- 階層スタック: 常に現在行の親ディレクトリをトップに保つ。
	local stack = {
		{ depth = 0, path = norm_root },
	}

	for lnum, line in ipairs(lines) do
		if line:match("%S") then
			local indent_len, id, _, name_part = render.parse_line_layout(line)
			-- ID 付き既存行では元のファイル名に含まれる前後空白を保持する。
			-- ID だけ残ってファイル名が空になった行は誤削除を防ぐため解析エラーとする。
			local effective_part = id and name_part or vim.trim(name_part)
			if id and effective_part == "" then
				errors[#errors + 1] = string.format(
					"L%d: ID /%04d のファイル名が空です（削除する場合は行全体を削除してください）",
					lnum,
					id
				)
			elseif effective_part ~= "" then
				local existing_node = id and nodes_by_id and nodes_by_id[id] or nil
				local has_trailing_slash = effective_part:sub(-1) == "/"
				-- 既存ディレクトリノードは末尾 `/` をうっかり消してもディレクトリ扱い・親スタックを維持する。
				local is_dir = has_trailing_slash or (existing_node ~= nil and node_mod.is_dir(existing_node))
				local clean_name = has_trailing_slash and effective_part:gsub("/+$", "") or effective_part
				local verr = validate_name(clean_name)
				if verr then
					errors[#errors + 1] = string.format("L%d: %s", lnum, verr)
				else
					local raw_depth = math.floor(indent_len / step) + 1
					-- 直前のディレクトリより急に2段以上深くインデントされた場合は、直近の有効な親直下へ丸める。
					while #stack > 1 and stack[#stack].depth >= raw_depth do
						stack[#stack] = nil
					end
					local parent = stack[#stack]
					local effective_depth = parent.depth + 1
					local target_path = node_mod.normalize_path(node_mod.join_path(parent.path, clean_name))

					if seen_targets[target_path] then
						errors[#errors + 1] = string.format(
							"L%d: パスが重複しています: %s (L%d と重複)",
							lnum,
							target_path,
							seen_targets[target_path]
						)
					else
						seen_targets[target_path] = lnum
					end

					entries[#entries + 1] = {
						lnum = lnum,
						id = id,
						name = clean_name,
						is_dir = is_dir,
						depth = effective_depth,
						parent_path = parent.path,
						target_path = target_path,
					}

					if is_dir then
						stack[#stack + 1] = {
							depth = effective_depth,
							path = target_path,
						}
					end
				end
			end
		end
	end

	return entries, errors
end

return M
