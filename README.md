# sap.nvim

A Neovim file explorer that blends **`oil.nvim`'s buffer-based editing experience** with a **hierarchical tree view**, **fast `snacks`-style live fuzzy search/filtering**, and **3-layer status highlighting**.

> **Sap** = the *oil* that flows through a *tree*.

![sap.nvim demo: hierarchical tree with git/modified status, oil-style inline rename & create, live fuzzy search with in-place edit, and delete confirmation](assets/demo.gif)

<sub>▶ [Higher-quality MP4 (208 KB, 32s)](assets/demo.mp4) · Tree expansion with Git/buffer status → inline rename &amp; create with live pending highlights (<code>:w</code>) → fast live fuzzy search &amp; in-place editing → safe delete confirmation float. Regenerate with <code>make demo</code>.</sub>

## Features

- **Edit your file tree like a normal buffer (`oil.nvim`-style):**
  - Rename inline (`cw`), create files/directories (`o` + name, trailing `/` for dirs, nested paths like `a/b/c.lua` supported), delete (`dd`), move across directories (`dd` → `p` or `>>` / `<<`), and copy recursively (`yy` → `p`).
  - Tree guides (`├─`, `└─`, `▾`, `▸`) and icons are rendered via `inline` extmarks while node IDs are hidden via `conceallevel=3`, so normal Vim motions never break tree formatting.
  - Safe `:w` execution: handles rename cycles (`a ↔ b`) via temporary staging, parent+child simultaneous renames, child rescue during parent deletion, OS Trash deletion, confirmation float for destructive changes, and LSP `workspace/willRenameFiles` / `didRenameFiles` + open buffer path sync.
- **Fast live fuzzy search & in-place filtered tree editing:**
  - Async file streaming via `fd` (with automatic fallback to `rg` → `find` → `vim.uv`) paired with a pure LuaJIT byte-level fuzzy matcher (`string.byte`, incremental refinement, 8ms frame time-slicing).
  - Supports `fzf`-style query syntax: space-separated AND, `'exact`, `^prefix`, `suffix$`, `!negate`, and `smartcase`, with `filename_bonus` and word-boundary scoring.
  - Renders matching results as a slim expanded tree with match character highlights—and lets you **edit filtered results directly** while protecting non-visible nodes from accidental deletion.
  - Pluggable search backend boundary (`lua/sap/search/init.lua`) ready for a future Rust (`frizbee`/`nucleo`) backend.
- **3-layer live status highlighting:**
  1. **Pending buffer edits** (before `:w`): real-time diff colors (`Create` / `Rename` / `Move` / `Copy` / `Delete`) and inline hints (`← old_name`, `+ new`).
  2. **Async Git status**: `git status --porcelain=v1 -z` with status bubbling up to parent directories.
  3. **Unsaved Neovim buffers**: live `●` indicator for files with `&modified = true`.
- **Flexible layouts & filesystem watcher:**
  - `sidebar` (left/right), `float`, and `replace` (`oil.nvim`-style) window modes.
  - Per-expanded-directory `vim.uv.fs_event` watcher (macOS & Linux compatible) with debounce and full resource cleanup on close.

## Requirements

- Neovim **0.11+**
- Optional (recommended):
  - [`fd`](https://github.com/sharkdp/fd) for fastest live search (falls back to `rg` → `find` → `vim.uv`)
  - `git` for Git status highlighting
  - [`mini.icons`](https://github.com/echasnovski/mini.icons) or [`nvim-web-devicons`](https://github.com/nvim-tree/nvim-web-devicons) for file icons

Run `:checkhealth sap` to verify your environment.

## Installation (`lazy.nvim`)

```lua
{
  "tyzerrr/sap.nvim",
  cmd = "Sap",
  keys = {
    { "<leader>e", function() require("sap").toggle() end, desc = "Toggle sap.nvim explorer" },
    { "-", function() require("sap").open({ kind = "float" }) end, desc = "Open sap.nvim (float)" },
  },
  opts = {},
}
```

## Commands

- `:Sap` — Open explorer in current working directory
- `:Sap [path]` — Open explorer at `[path]`
- `:Sap --sidebar` / `:Sap --float` / `:Sap --replace` — Open with specific layout
- `:Sap --left` / `:Sap --right` — Open sidebar on the left (default) or right side
- `:Sap --toggle` — Toggle explorer window

## Default Keymaps

| Key | Action |
| :--- | :--- |
| `<CR>` | Open file / Toggle directory expand |
| `<Tab>` | Toggle directory expand |
| `/` | Open live fuzzy search prompt |
| `<Esc>` | Clear search filter |
| `-` | Go to parent directory |
| `g.` | Toggle hidden files |
| `gR` | Refresh tree, git status, and search index |
| `<C-s>` / `<C-v>` | Open file in horizontal / vertical split |
| `g?` | Show help float |
| `q` | Close explorer |
| `:w` | Commit buffer edits to filesystem |

## Configuration

### Sidebar Position (`left` / `right`)

By default, the sidebar opens on the **left** (`view.position = "left"`). Set `view.position = "right"` to dock it on the right side instead:

```lua
require("sap").setup({
  view = {
    position = "right", -- "left" (default) | "right"
  },
})
```

You can also override the side per invocation via the Lua API or `:Sap` flags (even while the explorer is already open):

```lua
require("sap").open({ position = "left" })
require("sap").toggle({ position = "right" })
```

```vim
:Sap --left
:Sap --right
```

### Full Default Configuration

```lua
require("sap").setup({
  view = {
    kind = "sidebar", -- "sidebar" | "float" | "replace"
    position = "left", -- "left" (default) | "right"
    width = 38,
    show_hidden = false,
    reveal_on_open = true, -- auto-expand and focus the currently edited file on open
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
    confirm = "destructive", -- "destructive" | "always" | "never"
    lsp_rename = true,
  },
  search = {
    backend = "lua", -- "lua" | "auto"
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
})
```

## Development & Testing

```bash
make test          # Run full mini.test suite
make check-format  # Verify stylua formatting
```

See [`docs/architecture.html`](docs/architecture.html) for interactive architecture and sequence diagrams.

## License

MIT
