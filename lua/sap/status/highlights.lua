local M = {}

local augroup = nil

local definitions = {
	-- 基本ツリー表示
	SapDir = { link = "Directory" },
	SapFile = { link = "Normal" },
	SapLink = { link = "Special" },
	SapTreeGuide = { link = "NonText" },
	SapConcealId = { link = "Ignore" },
	SapMatchChar = { link = "IncSearch" },
	SapPromptNormal = { link = "NormalFloat" },
	SapPromptBorder = { link = "DiagnosticInfo" },
	SapPromptTitle = { link = "DiagnosticInfo" },
	SapPromptPrefix = { link = "DiagnosticInfo" },
	SapPromptMeta = { link = "Comment" },

	-- Layer 1: :w 前の保留中オペレーション
	SapPendingCreate = { link = "DiagnosticOk" },
	SapPendingRename = { link = "DiagnosticWarn" },
	SapPendingMove = { link = "DiagnosticWarn" },
	SapPendingCopy = { link = "DiagnosticInfo" },
	SapPendingDelete = { link = "DiagnosticError" },
	SapPendingHint = { link = "Comment" },

	-- Layer 2: Git ステータス
	SapGitModified = { link = "DiagnosticWarn" },
	SapGitAdded = { link = "DiagnosticOk" },
	SapGitUntracked = { link = "DiagnosticInfo" },
	SapGitDeleted = { link = "DiagnosticError" },
	SapGitRenamed = { link = "Special" },
	SapGitConflict = { link = "DiagnosticError" },
	SapGitIgnored = { link = "Comment" },

	-- Layer 3: Neovim 未保存バッファ
	SapBufModified = { link = "DiagnosticWarn" },

	-- Confirm Float
	SapConfirmTitle = { link = "Title" },
	SapConfirmHint = { link = "Comment" },
}

local function apply_all()
	for name, spec in pairs(definitions) do
		vim.api.nvim_set_hl(0, name, vim.tbl_extend("keep", { default = true }, spec))
	end
end

--- ハイライトグループを登録し、ColorScheme 変更時にも自動復元する。
function M.setup()
	apply_all()
	if not augroup then
		augroup = vim.api.nvim_create_augroup("SapHighlights", { clear = true })
		vim.api.nvim_create_autocmd("ColorScheme", {
			group = augroup,
			callback = apply_all,
		})
	end
end

local mini_icons_checked = false
local mini_icons = nil
local devicons_checked = false
local devicons = nil

--- アイコンとハイライトグループを返す（mini.icons -> nvim-web-devicons -> 組み込みフォールバック）。
---@param name string
---@param is_dir boolean
---@param expanded boolean
---@param enabled boolean
---@return string icon, string? hl
function M.get_icon(name, is_dir, expanded, enabled)
	if not enabled then
		if is_dir then
			return expanded and "▾ " or "▸ ", "SapDir"
		end
		return "  ", nil
	end

	if not mini_icons_checked then
		mini_icons_checked = true
		local ok, mod = pcall(require, "mini.icons")
		if ok and mod and type(mod.get) == "function" then
			mini_icons = mod
		end
	end

	if mini_icons then
		local category = is_dir and "directory" or "file"
		local ok, icon, hl = pcall(mini_icons.get, category, name)
		if ok and icon and icon ~= "" then
			return icon .. " ", hl
		end
	end

	if not is_dir then
		if not devicons_checked then
			devicons_checked = true
			local ok, mod = pcall(require, "nvim-web-devicons")
			if ok and mod and type(mod.get_icon) == "function" then
				devicons = mod
			end
		end
		if devicons then
			local ext = vim.fn.fnamemodify(name, ":e")
			local icon, hl = devicons.get_icon(name, ext, { default = true })
			if icon and icon ~= "" then
				return icon .. " ", hl
			end
		end
	end

	if is_dir then
		return expanded and "▾ " or "▸ ", "SapDir"
	end
	return "· ", "SapTreeGuide"
end

return M
