local M = {}

---@class SapViewConfig
---@field kind "sidebar"|"float"|"replace"
---@field position "left"|"right"
---@field width integer
---@field show_hidden boolean
---@field reveal_on_open boolean
---@field indent_width integer
---@field icons boolean
---@field float { width: number, height: number, border: string }

---@class SapFsConfig
---@field delete_to_trash boolean
---@field confirm "destructive"|"always"|"never"
---@field lsp_rename boolean

---@class SapSearchConfig
---@field backend "lua"|"auto"
---@field max_results integer
---@field smartcase boolean
---@field ignorecase boolean
---@field filename_bonus boolean
---@field tick_budget_ms integer
---@field hidden boolean
---@field ignored boolean

---@class SapStatusConfig
---@field git boolean
---@field pending boolean
---@field buf_modified boolean
---@field watch boolean

---@class SapKeymapsConfig
---@field open string|false
---@field toggle_expand string|false
---@field close string|false
---@field search string|false
---@field clear_search string|false
---@field toggle_hidden string|false
---@field refresh string|false
---@field parent string|false
---@field open_split string|false
---@field open_vsplit string|false
---@field help string|false

---@class SapConfig
---@field view SapViewConfig
---@field fs SapFsConfig
---@field search SapSearchConfig
---@field status SapStatusConfig
---@field keymaps SapKeymapsConfig

---@type SapConfig
M.defaults = {
	view = {
		kind = "sidebar",
		position = "left",
		width = 38,
		show_hidden = false,
		reveal_on_open = true,
		indent_width = 2,
		icons = true,
		float = {
			width = 0.7,
			height = 0.75,
			border = "rounded",
		},
	},
	fs = {
		delete_to_trash = true,
		confirm = "destructive",
		lsp_rename = true,
	},
	search = {
		backend = "lua",
		max_results = 200,
		smartcase = true,
		ignorecase = true,
		filename_bonus = true,
		tick_budget_ms = 8,
		hidden = false,
		ignored = false,
	},
	status = {
		git = true,
		pending = true,
		buf_modified = true,
		watch = true,
	},
	keymaps = {
		open = "<CR>",
		toggle_expand = "<Tab>",
		close = "q",
		search = "/",
		clear_search = "<Esc>",
		toggle_hidden = "g.",
		refresh = "gR",
		parent = "-",
		open_split = "<C-s>",
		open_vsplit = "<C-v>",
		help = "g?",
	},
}

---@type SapConfig
local current = vim.deepcopy(M.defaults)

--- サイドバーの表示位置を `"left" | "right"` へ正規化する（不正値はデフォルトの `"left"` へフォールバック）。
---@param pos any
---@return "left"|"right"
function M.normalize_position(pos)
	if pos == "right" then
		return "right"
	end
	return "left"
end

---@param opts? table
---@return SapConfig
function M.setup(opts)
	current = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
	current.view.position = M.normalize_position(current.view.position)
	if current.view.indent_width < 1 then
		current.view.indent_width = 2
	end
	if current.view.width < 16 then
		current.view.width = 16
	end
	if current.search.tick_budget_ms < 1 then
		current.search.tick_budget_ms = 8
	end
	return current
end

---@return SapConfig
function M.get()
	return current
end

return M
