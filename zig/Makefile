ZIG ?= zig

mini-sync: *.zig
	$(ZIG) build-exe main.zig --name mini-sync -O ReleaseSafe -target x86_64-linux -fsingle-threaded -fstrip --cache-dir .zig-cache --global-cache-dir .zig-cache
