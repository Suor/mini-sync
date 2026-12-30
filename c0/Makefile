mini-sync: *.c *.h
	$(CC) -std=gnu17 -O3 -flto=auto -fno-asynchronous-unwind-tables -ffreestanding -fbuiltin -nostdlib -static -fno-tree-loop-distribute-patterns -fstack-protector-strong -mstack-protector-guard=global -Wl,-z,noexecstack -Wall -Wextra -Wno-parentheses -Wno-sign-compare -Wno-unused-result -Wno-maybe-uninitialized -o $@ *.c
