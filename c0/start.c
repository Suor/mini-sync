// Запуск программы и то, что ядро передаёт на стеке.
#include "ms.h"
#include <linux/auxvec.h>
#include <linux/elf.h>

START;

int errno;
char **env;
static int (*vdso_clock)(int, struct timespec *);

// Его проверяет код, который вставляет -fstack-protector.
__attribute__((used)) uintptr_t __stack_chk_guard = 0x595e9fbd94fda766;
__attribute__((used)) _Noreturn void __stack_chk_fail(void) { die("stack is corrupted"); }

const char *getenv(const char *name) {
    size_t n = strlen(name);
    for (char **e = env; *e; e++)
        if (upto(*e, '=') == n && !memcmp(*e, name, n) && (*e)[n]) return *e + n + 1;
    return 0;
}

// Часы без входа в ядро: функция из страницы, которую оно само подкладывает программе.
static void *find_vdso(const u8 *elf, const char *name) {
    const Elf64_Ehdr *h = (void *)elf;
    const Elf64_Phdr *seg = (void *)(elf + h->e_phoff);
    const Elf64_Shdr *sec = (void *)(elf + h->e_shoff), *syms = 0;
    for (int i = 0; i < h->e_shnum; i++)
        if (sec[i].sh_type == SHT_DYNSYM) syms = &sec[i];
    while (seg < (Elf64_Phdr *)(elf + h->e_phoff) + h->e_phnum && seg->p_type != PT_LOAD) seg++;
    if (!syms || seg->p_type != PT_LOAD) return 0;
    const char *names = (char *)elf + sec[syms->sh_link].sh_offset;
    const Elf64_Sym *s = (void *)(elf + syms->sh_offset);
    for (size_t i = 0; i < syms->sh_size / sizeof *s; i++)
        if (s[i].st_shndx && !strcmp(names + s[i].st_name, name)) return (void *)(elf + seg->p_offset + s[i].st_value - seg->p_vaddr);
    return 0;
}

struct timespec clock_now(int which) {
    struct timespec t;
    if (!vdso_clock || vdso_clock(which, &t)) CALL(clock_gettime, which, &t);
    return t;
}

// Ищет в PATH, как оболочка.
void restart(char **argv) {
    if (find(*argv, '/', strlen(*argv))) execve(*argv, argv, env);
    char full[PATH];
    for (const char *p = getenv("PATH"); p && *p; p += upto(p, ':'), p += *p == ':')
        if (text(full, sizeof full, "%.*s/%s", (int)upto(p, ':'), p, *argv) < sizeof full) execve(full, argv, env);
}

__attribute__((used, optimize("no-stack-protector"))) _Noreturn void start(long *sp) {
    int argc = *sp;
    char **argv = (char **)sp + 1;
    env = argv + argc + 1;
    char **p = env;
    while (*p++);
    for (struct { u64 type; void *val; } *a = (void *)p; a->type; a++) {
        if (a->type == AT_SYSINFO_EHDR) vdso_clock = find_vdso(a->val, VDSO_CLOCK);
        if (a->type == AT_RANDOM) memcpy(&__stack_chk_guard, a->val, sizeof __stack_chk_guard);
    }
    exit(run_program(argc, argv));
}
