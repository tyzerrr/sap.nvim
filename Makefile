NVIM ?= nvim

.PHONY: test test-file deps format check-format demo

deps:
	@test -d deps/mini.nvim || git clone --depth 1 https://github.com/echasnovski/mini.nvim deps/mini.nvim

test: deps
	$(NVIM) --headless --noplugin -u scripts/minimal_init.lua -l scripts/run_tests.lua

# make test-file FILE=tests/test_matcher.lua
test-file: deps
	TEST_FILE=$(FILE) $(NVIM) --headless --noplugin -u scripts/minimal_init.lua -l scripts/run_tests.lua

format:
	stylua lua scripts tests $(wildcard plugin)

check-format:
	stylua --check lua scripts tests $(wildcard plugin)

demo:
	nix shell nixpkgs#vhs nixpkgs#ttyd nixpkgs#ffmpeg -c scripts/demo/render.sh
