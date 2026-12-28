local config = require("sap.config")
local highlights = require("sap.status.highlights")
local node_mod = require("sap.tree.node")

local M = {}

M.NS = vim.api.nvim_create_namespace("sap_tree")

--- 1行分の実バッファテキストを構築する（`<indent>/<04d> <name>[/]`）。
--- 罫線とアイコンは inline virt_text で描画するため、実テキストには含めない。
---@param row SapRow
---@param indent_width integer
---@return string
function M.format_line(row, indent_width)
	local indent = string.rep(" ", indent_width * math.max(0, row.depth - 1))
	local suffix = node_mod.is_dir(row.node) and "/" or ""
	return string.format("%s/%04d %s%s", indent, row.node.id, row.node.name, suffix)
end

--- ツリー罫線プレフィックス（inline virt_text 用）を作成する。
---@param row SapRow
---@param is_expanded boolean
---@return string
local function build_tree_prefix(row, is_expanded)
	local is_dir = node_mod.is_dir(row.node)
	if row.depth <= 1 then
		if is_dir then
			return is_expanded and "▾ " or "▸ "
		end
		return "  "
	end
	local branch = row.is_last and "└─ " or "├─ "
	if is_dir then
		return branch .. (is_expanded and "▾ " or "▸ ")
	end
	-- ディレクトリの開閉マーカーと同じ幅を空けないと、子ファイルが親ディレクトリと同じ列に並び階層が読めなくなる。
	return branch .. "  "
end

--- Git ステータスコードから表示用ハイライトとバッジ文字を返す。
---@param code string?
---@return string? hl, string? badge
local function git_hl_and_badge(code)
	if not code then
		return nil, nil
	end
	if code == "U" or code == "AA" or code == "UU" then
		return "SapGitConflict", "[!]"
	elseif code == "M" then
		return "SapGitModified", "[M]"
	elseif code == "A" then
		return "SapGitAdded", "[A]"
	elseif code == "?" then
		return "SapGitUntracked", "[?]"
	elseif code == "D" then
		return "SapGitDeleted", "[D]"
	elseif code == "R" then
		return "SapGitRenamed", "[R]"
	elseif code == "!" then
		return "SapGitIgnored", nil
	end
	return "SapGitModified", "[" .. code .. "]"
end

--- Pending 操作種別からハイライトグループを返す。
---@param op_type string?
---@return string?
local function pending_hl(op_type)
	if op_type == "create" then
		return "SapPendingCreate"
	elseif op_type == "rename" then
		return "SapPendingRename"
	elseif op_type == "move" then
		return "SapPendingMove"
	elseif op_type == "copy" then
		return "SapPendingCopy"
	elseif op_type == "delete" then
		return "SapPendingDelete"
	end
	return nil
end

--- バッファ行テキストを解析して ID・ファイル名開始列（0-based byte col）を返す。
---@param line string
---@return integer indent_len, integer? id, integer name_start_col, string name
function M.parse_line_layout(line)
	local indent_str, rest = line:match("^(%s*)(.*)$")
	local indent_len = #(indent_str or "")
	local id_prefix, id_str, name_part = rest:match("^(/(%d+) )(.*)$")
	if id_prefix and id_str then
		return indent_len, tonumber(id_str), indent_len + #id_prefix, name_part
	end
	return indent_len, nil, indent_len, rest
end

--- バッファのテキスト全体を rows に差し替える（undo 履歴を壊さず modified=false に戻す）。
---@param buf integer
---@param rows SapRow[]
---@param opts? { clear_undo?: boolean }
function M.write_lines(buf, rows, opts)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local cfg = config.get()
	local lines = {}
	for i, row in ipairs(rows) do
		lines[i] = M.format_line(row, cfg.view.indent_width)
	end

	local prev_undolevels = vim.api.nvim_get_option_value("undolevels", { buf = buf })
	if opts and opts.clear_undo then
		vim.api.nvim_set_option_value("undolevels", -1, { buf = buf })
	end
	local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
	if opts and opts.clear_undo then
		vim.api.nvim_set_option_value("undolevels", prev_undolevels, { buf = buf })
	end
	if not ok then
		error(err)
	end
	vim.api.nvim_set_option_value("modified", false, { buf = buf })
end

--- 現在のバッファ行に対して、ツリー罫線・アイコン・3層ステータス色分け・検索一致ハイライトを描画する。
--- テキスト自体は一切書き換えないため、編集中（TextChanged）にも安全に呼び出せる。
---@param buf integer
---@param ctx { rows?: SapRow[], rows_by_id?: table<integer, SapRow>, pending_by_line?: table<integer, { type: string, hint?: string }>, git_status?: table<string, string>, buf_modified?: table<string, boolean>, tree?: SapTree, is_filtered?: boolean }
function M.apply_decorations(buf, ctx)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local cfg = config.get()
	vim.api.nvim_buf_clear_namespace(buf, M.NS, 0, -1)

	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local rows_by_id = ctx.rows_by_id or {}
	if not next(rows_by_id) and ctx.rows then
		for _, r in ipairs(ctx.rows) do
			rows_by_id[r.node.id] = r
		end
	end

	local pending_by_line = ctx.pending_by_line or {}
	local git_status = (cfg.status.git and ctx.git_status) or {}
	local buf_modified = (cfg.status.buf_modified and ctx.buf_modified) or {}

	for lnum_1, line in ipairs(lines) do
		if line ~= "" then
			local lnum = lnum_1 - 1
			local indent_len, id, name_col, name_part = M.parse_line_layout(line)
			local row = id and rows_by_id[id] or nil
			local pending = cfg.status.pending and pending_by_line[lnum_1] or nil

			local is_dir = name_part:sub(-1) == "/"
			if row and not pending then
				is_dir = node_mod.is_dir(row.node)
			end
			local clean_name = is_dir and name_part:gsub("/$", "") or name_part
			local is_expanded = row and (ctx.is_filtered or row.node.expanded) or false

			-- 1. 親の縦罫線ガイド（インデント空白を inline で補強せず、文字位置をずらさないため overlay を使用）
			if row and row.ancestor_has_next then
				for level, has_next in ipairs(row.ancestor_has_next) do
					if has_next then
						local guide_col = (level - 1) * cfg.view.indent_width
						if guide_col < indent_len then
							pcall(vim.api.nvim_buf_set_extmark, buf, M.NS, lnum, guide_col, {
								virt_text = { { "│", "SapTreeGuide" } },
								virt_text_pos = "overlay",
								hl_mode = "combine",
							})
						end
					end
				end
			end

			-- 2. ツリー枝 + アイコンを inline virt_text としてファイル名直前に描画
			local virt_chunks = {}
			if row then
				local prefix = build_tree_prefix(row, is_expanded)
				virt_chunks[#virt_chunks + 1] = { prefix, "SapTreeGuide" }
			else
				-- 保存後の行と列を揃えるため、2階層目以降は枝（`├─ `）の幅だけ右へ寄せる。
				local branch_pad = indent_len >= cfg.view.indent_width and "   " or ""
				virt_chunks[#virt_chunks + 1] = { branch_pad .. "+ ", "SapPendingCreate" }
			end

			local icon, icon_hl = highlights.get_icon(clean_name, is_dir, is_expanded, cfg.view.icons)
			if icon ~= "" then
				virt_chunks[#virt_chunks + 1] = { icon, icon_hl or (is_dir and "SapDir" or "SapFile") }
			end

			pcall(vim.api.nvim_buf_set_extmark, buf, M.NS, lnum, name_col, {
				virt_text = virt_chunks,
				virt_text_pos = "inline",
				right_gravity = false,
			})

			-- 3. 3層優先度でファイル名の色を決定（Layer 1 Pending > Layer 2 Git > Base Dir/Link/File）
			local node_path = row and row.node.path or nil
			local g_code = node_path and git_status[node_path] or nil
			local g_hl, g_badge = git_hl_and_badge(g_code)
			local p_hl = pending and pending_hl(pending.type) or nil

			local name_hl = p_hl
				or g_hl
				or (is_dir and "SapDir" or (row and row.node.type == "link" and "SapLink" or "SapFile"))
			if name_hl and #line > name_col then
				pcall(vim.api.nvim_buf_set_extmark, buf, M.NS, lnum, name_col, {
					end_col = #line,
					hl_group = name_hl,
					priority = 110,
				})
			end

			-- 4. 検索マッチ文字のハイライト
			if row and row.match_positions and not pending then
				for _, pos in ipairs(row.match_positions) do
					local start_c = name_col + pos - 1
					if start_c < #line then
						pcall(vim.api.nvim_buf_set_extmark, buf, M.NS, lnum, start_c, {
							end_col = start_c + 1,
							hl_group = "SapMatchChar",
							priority = 150,
						})
					end
				end
			end

			-- 5. 行末バッジ（Pending ヒント / Git バッジ / 未保存バッファ ●）
			local eol_chunks = {}
			if pending and pending.hint then
				eol_chunks[#eol_chunks + 1] = { "  " .. pending.hint, p_hl or "SapPendingHint" }
			else
				if node_path and buf_modified[node_path] then
					eol_chunks[#eol_chunks + 1] = { " ●", "SapBufModified" }
				end
				if g_badge then
					eol_chunks[#eol_chunks + 1] = { " " .. g_badge, g_hl or "SapGitModified" }
				end
			end

			if #eol_chunks > 0 then
				pcall(vim.api.nvim_buf_set_extmark, buf, M.NS, lnum, 0, {
					virt_text = eol_chunks,
					virt_text_pos = "eol",
				})
			end
		end
	end
end

--- バッファに Conceal 用のシンタックスルールを設定する。
---@param win integer
---@param buf integer
function M.setup_conceal(win, buf)
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_set_option_value("conceallevel", 3, { win = win, scope = "local" })
		vim.api.nvim_set_option_value("concealcursor", "nvic", { win = win, scope = "local" })
	end
	if vim.api.nvim_buf_is_valid(buf) then
		vim.api.nvim_buf_call(buf, function()
			vim.cmd([[syntax clear]])
			vim.cmd([[syntax match SapConcealId /^\s*\zs\/\d\+ / conceal]])
		end)
	end
end

return M
