local M = {}

local sbyte = string.byte

-- ASCII 小文字変換テーブル（ホットループ内で string.lower の文字列生成を完全に回避するため）
local LOWER = {}
for b = 0, 255 do
	if b >= 65 and b <= 90 then
		LOWER[b] = b + 32
	else
		LOWER[b] = b
	end
end

local BYTE_SLASH = 47 -- '/'
local BYTE_UNDERSCORE = 95 -- '_'
local BYTE_DASH = 45 -- '-'
local BYTE_DOT = 46 -- '.'
local BYTE_SPACE = 32 -- ' '

---@param b integer
---@return boolean
local function is_upper(b)
	return b >= 65 and b <= 90
end

---@param b integer
---@return boolean
local function is_lower(b)
	return b >= 97 and b <= 122
end

---@param prev integer
---@param cur integer
---@return integer
local function boundary_bonus(prev, cur)
	if prev == BYTE_SLASH then
		return 24
	elseif prev == BYTE_UNDERSCORE or prev == BYTE_DASH or prev == BYTE_DOT or prev == BYTE_SPACE then
		return 18
	elseif is_lower(prev) and is_upper(cur) then
		return 14
	end
	return 0
end

--- 最後の `/` の位置（0 なら `/` なし）をバイト走査で求める。
---@param text string
---@return integer
local function find_last_slash(text)
	for i = #text, 1, -1 do
		if sbyte(text, i) == BYTE_SLASH then
			return i
		end
	end
	return 0
end

--- パターン文字列をバイト配列へ事前変換する。
---@param pattern string
---@param case_sensitive boolean
---@return integer[]
function M.to_bytes(pattern, case_sensitive)
	local out = {}
	for i = 1, #pattern do
		local b = sbyte(pattern, i)
		out[i] = case_sensitive and b or LOWER[b]
	end
	return out
end

--- 高速な純 LuaJIT ファジーマッチ＆スコア算出。
--- 不一致時は nil を即返却し、一致時は (score, positions) を返す。
---@param pat_bytes integer[]
---@param text string
---@param opts? { case_sensitive?: boolean, filename_bonus?: boolean }
---@return number? score, integer[]? positions
function M.fuzzy_match(pat_bytes, text, opts)
	local plen = #pat_bytes
	local tlen = #text
	if plen == 0 then
		return 0, {}
	end
	if plen > tlen then
		return nil, nil
	end

	local case_sensitive = opts and opts.case_sensitive or false
	local use_filename_bonus = not opts or opts.filename_bonus ~= false

	-- Phase 1: 高速前向きスキャン（不一致の大半を最小コストで即棄却）
	local p_idx = 1
	local first_pos = 0
	local last_pos = 0
	local target = pat_bytes[1]

	for i = 1, tlen do
		local b = sbyte(text, i)
		local cb = case_sensitive and b or LOWER[b]
		if cb == target then
			if p_idx == 1 then
				first_pos = i
			end
			if p_idx == plen then
				last_pos = i
				break
			end
			p_idx = p_idx + 1
			target = pat_bytes[p_idx]
		end
	end

	if last_pos == 0 then
		return nil, nil
	end

	-- Phase 2: 逆向きスキャンで最短スパン（タイトな塊）の開始位置を求める
	-- さらにファイル名側で後ろに別の塊があれば、よりスコアが高い塊を優先する。
	local best_positions = nil
	local best_score = -math.huge
	local last_slash = use_filename_bonus and find_last_slash(text) or 0

	---@param end_limit integer
	---@return number, integer[]
	local function eval_window(end_limit)
		local positions = {}
		local idx = plen
		local want = pat_bytes[idx]
		for i = end_limit, first_pos, -1 do
			local b = sbyte(text, i)
			local cb = case_sensitive and b or LOWER[b]
			if cb == want then
				positions[idx] = i
				idx = idx - 1
				if idx == 0 then
					break
				end
				want = pat_bytes[idx]
			end
		end

		local score = 0
		local consecutive = 0
		for k = 1, plen do
			local pos = positions[k]
			local cur_b = sbyte(text, pos)
			score = score + 16

			if pos == 1 then
				score = score + 20
			else
				score = score + boundary_bonus(sbyte(text, pos - 1), cur_b)
			end

			if use_filename_bonus and pos > last_slash then
				score = score + 12
			end

			if k > 1 then
				local gap = pos - positions[k - 1] - 1
				if gap == 0 then
					consecutive = consecutive + 1
					score = score + 16 + math.min(consecutive * 4, 24)
				else
					consecutive = 0
					score = score - (3 + (gap - 1))
				end
			end
		end

		-- ファイル名先頭一致と短いパスへのタイブレーク加点
		if use_filename_bonus and positions[1] == last_slash + 1 then
			score = score + 22
		end
		score = score - (tlen * 0.1)
		return score, positions
	end

	-- 最初に到達した末尾スパンを評価
	best_score, best_positions = eval_window(last_pos)

	-- ファイル名部分（last_slash 以降）だけで完結する一致があるならそちらも評価し高い方を採用
	if use_filename_bonus and last_slash > 0 and last_slash < tlen then
		local fp = 1
		local ftarget = pat_bytes[1]
		local fend = 0
		for i = last_slash + 1, tlen do
			local b = sbyte(text, i)
			local cb = case_sensitive and b or LOWER[b]
			if cb == ftarget then
				if fp == plen then
					fend = i
					break
				end
				fp = fp + 1
				ftarget = pat_bytes[fp]
			end
		end
		if fend > 0 and fend ~= last_pos then
			local fscore, fpos = eval_window(fend)
			if fscore > best_score then
				best_score = fscore
				best_positions = fpos
			end
		end
	end

	return best_score, best_positions
end

--- 部分一致（exact / prefix / suffix）の高速検索と一致位置を返す。
---@param pat_bytes integer[]
---@param text string
---@param mode "exact"|"prefix"|"suffix"
---@param opts? { case_sensitive?: boolean, filename_bonus?: boolean }
---@return number? score, integer[]? positions
function M.exact_match(pat_bytes, text, mode, opts)
	local plen = #pat_bytes
	local tlen = #text
	if plen == 0 then
		return 0, {}
	end
	if plen > tlen then
		return nil, nil
	end

	local case_sensitive = opts and opts.case_sensitive or false
	local use_filename_bonus = not opts or opts.filename_bonus ~= false

	local function matches_at(start_idx)
		for k = 1, plen do
			local b = sbyte(text, start_idx + k - 1)
			local cb = case_sensitive and b or LOWER[b]
			if cb ~= pat_bytes[k] then
				return false
			end
		end
		return true
	end

	local match_start = nil
	if mode == "prefix" then
		if matches_at(1) then
			match_start = 1
		end
	elseif mode == "suffix" then
		local s = tlen - plen + 1
		if matches_at(s) then
			match_start = s
		end
	else
		local first_b = pat_bytes[1]
		for i = 1, tlen - plen + 1 do
			local b = sbyte(text, i)
			local cb = case_sensitive and b or LOWER[b]
			if cb == first_b and matches_at(i) then
				match_start = i
				break
			end
		end
	end

	if not match_start then
		return nil, nil
	end

	local positions = {}
	for k = 1, plen do
		positions[k] = match_start + k - 1
	end

	local last_slash = use_filename_bonus and find_last_slash(text) or 0
	local score = plen * 32
	if match_start == 1 or (match_start > 1 and sbyte(text, match_start - 1) == BYTE_SLASH) then
		score = score + 28
	end
	if use_filename_bonus and match_start > last_slash then
		score = score + plen * 12
	end
	score = score - (tlen * 0.1)
	return score, positions
end

return M
