// Всё, что зависит от процессора.
#pragma once
#include <asm/unistd.h>

#if defined __x86_64__

static inline long syscall6(long n, long a, long b, long c, long d, long e, long f) {
    register long r10 __asm__("r10") = d, r8 __asm__("r8") = e, r9 __asm__("r9") = f;
    __asm__ volatile("syscall" : "+a"(n) : "D"(a), "S"(b), "d"(c), "r"(r10), "r"(r8), "r"(r9) : "rcx", "r11", "memory");
    return n;
}

// Ядро кладёт на стек argc, argv, окружение и auxv.
#define START __asm__(".globl _start\n_start:\n xor %ebp, %ebp\n mov %rsp, %rdi\n and $-16, %rsp\n call start\n")
#define VDSO_CLOCK "__vdso_clock_gettime"

// Микрокод копирует и заполняет длинное не хуже векторных циклов и не знает о них.
static inline void *copy_long(void *to, const void *from, size_t n) {
    void *d = to;
    __asm__ volatile("rep movsb" : "+D"(d), "+S"(from), "+c"(n) : : "memory");
    return to;
}
static inline void *fill_long(void *to, int c, size_t n) {
    void *d = to;
    __asm__ volatile("rep stosb" : "+D"(d), "+c"(n) : "a"(c) : "memory");
    return to;
}
#define LONG 1024

#elif defined __aarch64__

static inline long syscall6(long n, long a, long b, long c, long d, long e, long f) {
    register long x8 __asm__("x8") = n, x0 __asm__("x0") = a, x1 __asm__("x1") = b, x2 __asm__("x2") = c;
    register long x3 __asm__("x3") = d, x4 __asm__("x4") = e, x5 __asm__("x5") = f;
    __asm__ volatile("svc 0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
    return x0;
}

#define START __asm__(".globl _start\n_start:\n mov x29, #0\n mov x30, #0\n mov x0, sp\n b start\n")
#define VDSO_CLOCK "__kernel_clock_gettime"
// Отдельной команды для длинного нет: всё идёт векторным циклом.
#define LONG -1ul
static inline void *copy_long(void *to, const void *from, size_t n) { return (void)from, (void)n, to; }
static inline void *fill_long(void *to, int c, size_t n) { return (void)c, (void)n, to; }

#else
#error "этот процессор ещё не описан"
#endif
