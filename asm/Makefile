mini-sync: *.asm *.inc
	nasm -f elf64 -Werror -o mini-sync.o main.asm
	ld -static -z noexecstack -o $@ mini-sync.o
	rm mini-sync.o
