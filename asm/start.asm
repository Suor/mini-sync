; Запуск программы и то, что ядро передаёт на стеке.

AT_SYSINFO_EHDR equ 33

struc Elf
    resb 0x20
    .phoff resq 1
    .shoff resq 1
    resb 8
    .phnum resw 1
    resw 1
    .shnum resw 1
endstruc
struc LoadSegment
    .type resd 1
    resd 1
    .offset resq 1
    .vaddr resq 1
    resb 32
endstruc
struc ElfSection
    resd 1
    .type resd 1
    resq 2
    .offset resq 1
    .size resq 1
    .link resd 1
    resb 20
endstruc
struc Symbol
    .name resd 1
    resw 1
    .section resw 1
    .value resq 1
    resq 1
endstruc
PT_LOAD equ 1
SHT_DYNSYM equ 11

section .bss
env: resq 1
vdso_clock: resq 1

section .text

global _start
_start:
    mov rbx, [rsp]              ; argc, argv, окружение и auxv лежат подряд
    lea r12, [rsp + 8]
    lea rax, [r12 + rbx * 8 + 8]
    mov [env], rax
.skip_env:
    add rax, 8
    cmp qword [rax - 8], 0
    jne .skip_env
.aux:
    cmp qword [rax], 0
    je .run
    cmp qword [rax], AT_SYSINFO_EHDR
    je .vdso
    add rax, 16
    jmp .aux
.vdso:
    invoke find_vdso, [rax + 8]
    mov [vdso_clock], rax
.run:
    invoke run_program, rbx, r12
    mov edi, eax
    jmp exit

; find_vdso(начало страницы) → часы без входа в ядро: функция, которую оно само подкладывает программе; 0 — её нет.
proc find_vdso, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov rax, [rbx + Elf.shoff]
    add rax, rbx
    movzx ecx, word [rbx + Elf.shnum]
.section:
    test ecx, ecx
    jz .none
    cmp dword [rax + ElfSection.type], SHT_DYNSYM
    je .symbols
    add rax, ElfSection_size
    dec ecx
    jmp .section
.symbols:
    mov r12, [rax + ElfSection.offset]
    add r12, rbx                ; r12 — символы до r13
    mov r13, [rax + ElfSection.size]
    add r13, r12
    mov ecx, [rax + ElfSection.link]
    imul rcx, rcx, ElfSection_size
    add rcx, [rbx + Elf.shoff]
    mov r14, [rbx + rcx + ElfSection.offset]
    add r14, rbx                ; r14 — их имена

    mov r15, [rbx + Elf.phoff]
    add r15, rbx
    movzx ecx, word [rbx + Elf.phnum]
.segment:
    test ecx, ecx
    jz .none
    cmp dword [r15 + LoadSegment.type], PT_LOAD
    je .symbol
    add r15, LoadSegment_size
    dec ecx
    jmp .segment

.symbol:
    cmp r12, r13
    jae .none
    cmp word [r12 + Symbol.section], 0
    je .step
    mov eax, [r12 + Symbol.name]
    invoke same_text, &r14 + rax, "__vdso_clock_gettime"
    je .found
.step:
    add r12, Symbol_size
    jmp .symbol
.found:
    mov rax, [r12 + Symbol.value]
    add rax, [r15 + LoadSegment.offset]
    sub rax, [r15 + LoadSegment.vaddr]
    add rax, rbx
    return
.none:
    xor eax, eax
    return
endproc

; clock_now(какие часы) → rax — секунды, rdx — наносекунды
proc clock_now, rbx
    local %$time, 16
    frame
    mov rbx, rdi
    mov rax, [vdso_clock]
    test rax, rax
    jz .kernel
    and rsp, -16
    lea rsi, [%$time]
    call rax
    test eax, eax
    jz .done
.kernel:
    sys clock_gettime, rbx, &%$time
.done:
    mov rax, [%$time]
    mov rdx, [%$time + 8]
    return
endproc

; getenv(имя) → значение или 0
proc getenv, rbx, r12, r13
    mov r12, rdi
    call str_len
    mov r13, rax
    mov rbx, [env]
.next:
    mov rdi, [rbx]
    test rdi, rdi
    jz .none
    invoke upto, rdi, '='
    cmp rax, r13
    jne .step
    invoke same_bytes, rdi, r12, r13
    jne .step
    mov rax, [rbx]
    add rax, r13
    cmp byte [rax], '='
    jne .step
    inc rax
    return
.step:
    add rbx, 8
    jmp .next
.none:
    xor eax, eax
    return
endproc

; restart(argv): ищет в PATH, как оболочка; возвращается, только если не вышло, с последней ошибкой.
proc restart, rbx, r12, r13, r14, r15
    local %$full, PATH
    frame
    mov rbx, rdi
    mov r12, [rdi]
    mov r15, -ENOENT
    invoke str_len, r12
    invoke find, r12, '/', rax
    test rax, rax
    jz .search
    sys execve, r12, rbx, [env]
    mov r15, rax
.search:
    invoke getenv, "PATH"
    test rax, rax
    jz .done
    mov r13, rax
.next:
    cmp byte [r13], 0
    je .done
    invoke upto, r13, ':'
    mov r14, rax
    text &%$full, PATH, "%.*s/%s", r14, r13, r12
    cmp rax, PATH
    jae .step
    sys execve, &%$full, rbx, [env]
    mov r15, rax
.step:
    add r13, r14
    cmp byte [r13], ':'
    jne .next
    inc r13
    jmp .next
.done:
    mov rax, r15
    return
endproc
