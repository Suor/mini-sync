; Что начнёт и что перестанет синхронизироваться с новой настройкой.

section .bss
check_path: resb 2 * PATH
check_rel: resq 1               ; часть check_path от корня папки
check_lines: resb Buf_size      ; об одной папке
check_out: resb Buf_size
total_files: resq 1
total_size: resq 1
removed: resb 1                 ; что-то перестаёт синхронизироваться

section .text

; step_rel(Rules, что с каталогом выше, каталог ли) → что с check_rel
step_rel:
    mov eax, esi
    cmp esi, SHUT
    je .done
    mov r8, rdx
    mov r9, rdi
    mov rdi, [check_rel]
    call str_len
    mov rdx, rdi
    invoke step, r9, rsi, rdx, rax, r8
.done:
    ret

; enter_name(длина пути, имя, Stat): дописывает имя к пути → 0 — его уже нет или путь слишком длинный
proc enter_name
    mov r8, rdx
    lea rdx, [check_path + rdi]
    mov rdi, rsi
    call str_len
    lea rcx, [rdx + rax + 2]
    mov r9, [check_rel]
    add r9, PATH
    cmp rcx, r9
    ja .no
    mov byte [rdx], '/'
    mov rsi, rdi
    invoke copy, &rdx + 1, rsi, &rax + 1
    sys newfstatat, AT_FDCWD, &check_path, r8, AT_SYMLINK_NOFOLLOW
    test rax, rax
    js .no
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; is_dir(Stat): ZF
is_dir:
    mov eax, [rdi + Stat.mode]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    ret

; total(Rules, что с каталогом, Stat): прибавляет к total_files и total_size
proc total, rbx, r12, r13, r14, r15
    local %$names, Names_size
    local %$st, Stat_size
    frame
    mov r14, rdi
    mov r15d, esi
    mov rbx, rdx
    invoke is_dir, rbx
    je .dir
    inc qword [total_files]
    mov eax, [rbx + Stat.mode]
    and eax, S_IFMT
    cmp eax, S_IFREG
    jne .done
    mov rax, [rbx + Stat.size]
    add [total_size], rax
    jmp .done
.dir:
    invoke str_len, &check_path
    mov r12, rax                ; r12 — длина пути каталога
    invoke open_names, &check_path, &%$names
    mov rbx, [%$names + Names.list]
    mov r13, [%$names + Names.n]
.next:
    test r13, r13
    jz .close
    dec r13
    invoke enter_name, r12, [rbx + Name.text], &%$st
    add rbx, Name_size
    test eax, eax
    jz .next
    invoke is_dir, &%$st
    sete dl
    movzx edx, dl
    invoke step_rel, r14, r15, rdx
    cmp eax, SHUT
    je .next
    invoke total, r14, rax, &%$st
    jmp .next
.close:
    invoke close_names, &%$names
    mov byte [check_path + r12], 0
.done:
    return
endproc

; walk(Rules прежние, что с каталогом, Rules новые, что с каталогом): дописывает разницу в check_lines
proc walk, rbx, r12, r13, r14, r15
    local %$old_gate
    local %$new_gate
    local %$was
    local %$now
    local %$dir
    local %$names, Names_size
    local %$st, Stat_size
    frame
    mov r14, rdi
    mov r15, rdx
    mov [%$old_gate], esi
    mov [%$new_gate], ecx
    invoke str_len, &check_path
    mov r12, rax
    invoke open_names, &check_path, &%$names
    mov rbx, [%$names + Names.list]
    mov r13, [%$names + Names.n]
.next:
    test r13, r13
    jz .close
    dec r13
    invoke enter_name, r12, [rbx + Name.text], &%$st
    add rbx, Name_size
    test eax, eax
    jz .next
    invoke is_dir, &%$st
    sete dl
    movzx edx, dl
    mov [%$dir], edx
    invoke step_rel, r14, dword [%$old_gate], rdx
    mov [%$was], eax
    invoke step_rel, r15, dword [%$new_gate], dword [%$dir]
    mov [%$now], eax
    cmp eax, SHUT
    je .shut
    cmp dword [%$was], SHUT
    je .added
    cmp dword [%$dir], 0
    je .next
    invoke walk, r14, dword [%$was], r15, dword [%$now]
    jmp .next
.shut:
    cmp dword [%$was], SHUT
    je .next
    mov byte [removed], 1
    print &check_lines, "    - %s", [check_rel]
    mov rdi, r14
    mov esi, [%$was]
    jmp .total
.added:
    print &check_lines, "    + %s", [check_rel]
    mov rdi, r15
    mov esi, [%$now]
.total:
    cmp dword [%$dir], 0
    je .end_line
    mov qword [total_files], 0
    mov qword [total_size], 0
    invoke total, rdi, rsi, &%$st
    mov rax, [total_size]
    add rax, 999999
    xor edx, edx
    mov ecx, 1000000
    div rcx
    mov rcx, rax
    print &check_lines, "/  (files: %u, MB: %u)", [total_files], rcx
.end_line:
    print &check_lines, `\n`
    jmp .next
.close:
    invoke close_names, &%$names
    mov byte [check_path + r12], 0
    return
endproc

; named(Config, имя) → Folder с этим именем или 0
proc named, rbx, r12, r13
    mov rbx, [rdi + Config.folders]
    mov r12, [rdi + Config.nfolders]
    mov r13, rsi
.next:
    test r12, r12
    jz .none
    invoke same_text, [rbx + Folder.name], r13
    je .done
    add rbx, Folder_size
    dec r12
    jmp .next
.none:
    xor ebx, ebx
.done:
    mov rax, rbx
    return
endproc

; check(Config действующая, Config новая): у действующей нет папок, если её самой ещё нет
proc check, rbx, r12, r13, r14, r15
    local %$new
    local %$same
    local %$st, Stat_size
    frame
    mov r12, rdi
    mov [%$new], rsi
    mov byte [%$same], 1
    mov rbx, [rsi + Config.folders]
    mov r13, [rsi + Config.nfolders]
.folder:
    test r13, r13
    jz .gone
    dec r13
    invoke named, r12, [rbx + Folder.name]
    mov r14, rax                ; r14 — та же папка в действующей или 0
    ; Корень `/` уже кончается на `/`.
    mov rdx, [rbx + Folder.root]
    lea rax, [rdx + 1]
    cmp byte [rdx + 1], 0
    cmove rdx, rax
    text &check_path, PATH, "%s", rdx
    lea rax, [check_path + rax + 1]
    mov [check_rel], rax
    invoke clear, &check_lines
    xor edi, edi
    mov esi, SHUT
    test r14, r14
    jz .walk
    lea rdi, [r14 + Folder.rules]
    mov esi, OPEN
.walk:
    invoke walk, rdi, rsi, &rbx + Folder.rules, OPEN
    load r15, ""
    test r14, r14
    jnz .known
    load r15, "  new, no such directory here, it will be created"
    sys newfstatat, AT_FDCWD, [rbx + Folder.root], &%$st, 0
    test rax, rax
    js .print
    invoke is_dir, &%$st
    jne .print
    load r15, "  new"
    jmp .print
.known:
    cmp qword [check_lines + Buf.len], 0
    je .step
.print:
    mov byte [%$same], 0
    invoke show, [rbx + Folder.name]
    mov rcx, rax
    print &check_out, "%s%s", rcx, r15
    print &check_out, `\n`
    mov rdx, [check_lines + Buf.len]
    test rdx, rdx
    jz .step
    invoke put, &check_out, [check_lines + Buf.p], rdx
.step:
    add rbx, Folder_size
    jmp .folder

.gone:
    mov rbx, [r12 + Config.folders]
    mov r13, [r12 + Config.nfolders]
.old:
    test r13, r13
    jz .end
    dec r13
    mov r14, [rbx + Folder.name]
    add rbx, Folder_size
    invoke named, [%$new], r14
    test rax, rax
    jnz .old
    mov byte [%$same], 0
    mov byte [removed], 1
    invoke show, r14
    mov rcx, rax
    print &check_out, `%s  is not synced anymore\n`, rcx
    jmp .old
.end:
    cmp byte [%$same], 0
    je .changed
    print &check_out, `same files\n`
.changed:
    cmp byte [removed], 0
    je .write
    print &check_out, `What stops syncing stays on both machines.\n`
.write:
    invoke write_all, 1, [check_out + Buf.p], [check_out + Buf.len]
    return
endproc
