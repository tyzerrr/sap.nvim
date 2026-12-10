local score_mod = require("sap.search.score")

local M = {}

---@class SapToken
---@field kind "fuzzy"|"exact"|"prefix"|"suffix"
---@field negate boolean
---@field raw string
---@field bytes integer[]
---@field case_sensitive boolean

---@class SapCompiledQuery
---@field raw string
---@field tokens SapToken[]
---@field filename_bonus boolean

--- トークンに大文字が含まれているかを判定する（smartcase 用）。
---@param str string
---@return boolean
local function has_uppercase(str)
	return str:match("%u") ~= nil
end

--- fzf 風クエリ文字列をトークン列へコンパイルする。
--- 対応構文: スペース区切り AND / 'exact / ^prefix / suffix$ / !not
---@param query string
---@param opts? { smartcase?: boolean, ignorecase?: boolean, filename_bonus?: boolean }
---@return SapCompiledQuery
function M.compile(query, opts)
	local smartcase = not opts or opts.smartcase ~= false
	local ignorecase = not opts or opts.ignorecase ~= false
	local filename_bonus = not opts or opts.filename_bonus ~= false

	local tokens = {}
	for raw_tok in (query or ""):gmatch("%S+") do
		local tok = raw_tok
		local negate = false
		if tok:sub(1, 1) == "!" and #tok > 1 then
			negate = true
			tok = tok:sub(2)
		end

		local kind = "fuzzy"
		if tok:sub(1, 1) == "'" and #tok > 1 then
			kind = "exact"
			tok = tok:sub(2)
		elseif tok:sub(1, 1) == "^" and #tok > 1 then
			kind = "prefix"
			tok = tok:sub(2)
		elseif tok:sub(-1) == "$" and #tok > 1 then
			kind = "suffix"
			tok = tok:sub(1, -2)
		elseif negate then
			-- `!foo` は fzf 仕様に合わせてデフォルト exact 除外にする
			kind = "exact"
		end

		local case_sensitive = not ignorecase or (smartcase and has_uppercase(tok))
		if tok ~= "" then
			tokens[#tokens + 1] = {
				kind = kind,
				negate = negate,
				raw = tok,
				bytes = score_mod.to_bytes(tok, case_sensitive),
				case_sensitive = case_sensitive,
			}
		end
	end

	return {
		raw = query or "",
		tokens = tokens,
		filename_bonus = filename_bonus,
	}
end

--- コンパイル済みクエリで 1 パスを評価し、全トークン一致時のみ (total_score, merged_positions) を返す。
---@param compiled SapCompiledQuery
---@param text string
---@return number? score, integer[]? positions
function M.match(compiled, text)
	local tokens = compiled.tokens
	if #tokens == 0 then
		return 0, {}
	end

	local total_score = 0
	local pos_set = {}

	for _, tok in ipairs(tokens) do
		local opts = {
			case_sensitive = tok.case_sensitive,
			filename_bonus = compiled.filename_bonus,
		}
		local s, pos
		if tok.kind == "fuzzy" then
			s, pos = score_mod.fuzzy_match(tok.bytes, text, opts)
		else
			s, pos = score_mod.exact_match(tok.bytes, text, tok.kind, opts)
		end

		if tok.negate then
			if s ~= nil then
				return nil, nil
			end
		else
			if s == nil then
				return nil, nil
			end
			total_score = total_score + s
			if pos then
				for _, p in ipairs(pos) do
					pos_set[p] = true
				end
			end
		end
	end

	local merged = {}
	for p in pairs(pos_set) do
		merged[#merged + 1] = p
	end
	table.sort(merged)
	return total_score, merged
end

return M
