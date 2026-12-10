-- デモ録画専用の最小 Neovim 設定（既存ユーザー設定のノイズを避けつつ TokyoNight + mini.icons を読み込む）。
local repo_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
vim.opt.rtp:prepend(repo_root)

local lazy_dir = vim.fn.expand("~/.local/share/nvim/lazy")
for _, plugin in ipairs({ "tokyonight.nvim", "mini.icons" }) do
	local p = lazy_dir .. "/" .. plugin
	if vim.fn.isdirectory(p) == 1 then
		vim.opt.rtp:prepend(p)
	end
end

vim.opt.termguicolors = true
vim.opt.number = true
vim.opt.relativenumber = false
vim.opt.signcolumn = "yes"
vim.opt.swapfile = false
vim.opt.laststatus = 3
vim.opt.cmdheight = 1
vim.opt.showmode = true
vim.opt.updatetime = 100
vim.opt.shortmess:append("I")

local ok_icons, mini_icons = pcall(require, "mini.icons")
if ok_icons then
	mini_icons.setup()
end

if not pcall(vim.cmd.colorscheme, "tokyonight-night") then
	pcall(vim.cmd.colorscheme, "habamax")
end

-- sap.nvim を初期化（デモ用の一時ディレクトリなので Trash ではなく即時削除 + 確認フロート有効）
require("sap").setup({
	view = {
		kind = "sidebar",
		position = "left",
		width = 44,
		indent_width = 2,
		icons = true,
	},
	fs = {
		delete_to_trash = false,
		confirm = "destructive",
		lsp_rename = false,
	},
	status = {
		git = true,
		pending = true,
		buf_modified = true,
		watch = true,
	},
})

-- 起動直後に開いているファイルへ 1 行だけ未保存変更を入れ、ツリー上の `●` バッジを見せる。
vim.api.nvim_create_autocmd("VimEnter", {
	once = true,
	callback = function()
		vim.schedule(function()
			local buf = vim.api.nvim_get_current_buf()
			if vim.api.nvim_buf_get_name(buf):match("app%.lua$") then
				local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
				lines[#lines + 1] = "-- unsaved change (shown as ● in sap.nvim)"
				vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
			end
		end)
	end,
})
