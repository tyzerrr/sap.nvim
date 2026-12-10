#!/usr/bin/env bash
# sap.nvim デモ用のサンプル Git リポジトリを作成する。
set -euo pipefail

dir=${1:-/tmp/sap-demo}
rm -rf "$dir"
mkdir -p "$dir/src/components" "$dir/tests"

cat <<'EOF' > "$dir/src/app.lua"
local router = require("src.router")
local button = require("src.components.button")

local M = {}

function M.start(opts)
	local routes = router.build(opts or {})
	local primary = button.render({ label = "Launch", variant = "primary" })
	return {
		routes = routes,
		cta = primary,
	}
end

return M
EOF

cat <<'EOF' > "$dir/src/router.lua"
local M = {}

function M.build(opts)
	return {
		{ path = "/", handler = "home" },
		{ path = "/files", handler = "explorer" },
	}
end

return M
EOF

cat <<'EOF' > "$dir/src/legacy_utils.lua"
local M = {}

function M.trim(s)
	return (s:gsub("^%s*(.-)%s*$", "%1"))
end

return M
EOF

cat <<'EOF' > "$dir/src/components/button.lua"
local M = {}

function M.render(props)
	return string.format("[%s:%s]", props.variant or "default", props.label or "")
end

return M
EOF

cat <<'EOF' > "$dir/src/components/modal.lua"
local M = {}

function M.open(title)
	return { title = title, visible = true }
end

return M
EOF

cat <<'EOF' > "$dir/tests/test_router.lua"
local router = require("src.router")
assert(#router.build() == 2)
EOF

cat <<'EOF' > "$dir/Makefile"
.PHONY: test
test:
	lua tests/test_router.lua
EOF

cat <<'EOF' > "$dir/README.md"
# sap-demo

Sample project for demonstrating sap.nvim.
EOF

git -C "$dir" init -q -b main
git -C "$dir" config user.name "Demo User"
git -C "$dir" config user.email "demo@example.com"
git -C "$dir" config commit.gpgsign false
git -C "$dir" add .
git -C "$dir" commit -q -m "chore: initial commit"

# Git ステータス色分けを見せるため Modified と Untracked を用意する。
cat <<'EOF' >> "$dir/src/router.lua"

function M.match(routes, path)
	for _, r in ipairs(routes) do
		if r.path == path then
			return r
		end
	end
	return nil
end
EOF

cat <<'EOF' > "$dir/src/components/toast.lua"
local M = {}

function M.notify(msg)
	return "[toast] " .. msg
end

return M
EOF
