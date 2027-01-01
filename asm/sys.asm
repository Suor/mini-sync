; Память, буферы, хеш, часы, файлы.

LIMIT equ 1 << 34

section .bss
alignb 4096
scratch: resb BLOCK             ; общий: его содержимое нужно, только пока не вызвано ничего своего
; Память настройки: растёт подряд, освобождается только возвратом к прежней длине.
arena: resb Buf_size

section .text

; ---- Память ----

; reserve(размер) → адрес
proc reserve, rbx, r12
    mov r12, rdi
    mov rsi, rdi
    sys mmap, 0, rsi, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0
    cmp rax, -4096
    ja .full
    mov rbx, rax
    ; Ядро отдаёт большую страницу целиком, а таблицы заняты далеко не полностью.
    ; Ядро без больших страниц ответит ошибкой, она никому не нужна.
    sys madvise, rbx, r12, MADV_NOHUGEPAGE
    mov rax, rbx
    return
.full:
    die "out of memory"
endproc

; unreserve(адрес или 0, размер)
unreserve:
    test rdi, rdi
    jz .done
    sys munmap
.done:
    ret

; release(адрес, занято): большое отдаёт системе, малое оставляет — оно скоро понадобится снова.
release:
    cmp rsi, 1 << 20
    jbe .done
    sys madvise, rdi, rsi, MADV_DONTNEED
.done:
    ret

; give_back(адрес или 0): возвращает системе всё, что занято из зарезервированного; дальше там нули.
give_back:
    test rdi, rdi
    jz .done
    sys madvise, rdi, 1 << 30, MADV_DONTNEED
.done:
    ret

; clear(буфер)
clear:
    xor esi, esi
    xchg rsi, [rdi + Buf.len]
    mov rdi, [rdi + Buf.p]
    jmp release

; free_buf(буфер)
free_buf:
    xor eax, eax
    mov [rdi + Buf.len], rax
    xchg rax, [rdi + Buf.p]
    invoke unreserve, rax, LIMIT
    ret

; room(буфер, n) → место под n байт в конце; занято оно, только когда прибавят len.
; Портит, кроме rax, только rcx, r8–r11.
room:
    cmp qword [rdi + Buf.p], 0
    je .first
    mov rax, [rdi + Buf.len]
    lea rcx, [rax + rsi]
    mov r8, LIMIT
    cmp rcx, r8
    ja .full
    add rax, [rdi + Buf.p]
    ret
.first:
    push rdi
    push rsi
    push rdx
    invoke reserve, LIMIT
    pop rdx
    pop rsi
    pop rdi
    mov [rdi + Buf.p], rax
    jmp room
.full:
    die "buffer overflow"

; put(буфер, байты, сколько) → куда легли. rdi остаётся прежним, как и у put8…put64 и put_text.
put:
    xchg rsi, rdx
    call room
    add [rdi + Buf.len], rsi
    push rdi
    mov rdi, rax
    mov rcx, rsi
    mov rsi, rdx
    rep movsb
    pop rdi
    ret

%macro putter 3 ; имя, байт, регистр
%1:
    mov rdx, rsi
    mov esi, %2
    call room
    mov [rax], %3
    add [rdi + Buf.len], rsi
    ret
%endmacro
; putN(буфер, число)
putter put8, 1, dl
putter put16, 2, dx
putter put32, 4, edx
putter put64, 8, rdx

; put_text(буфер, байты, сколько): длина и сами байты
put_text:
    push rsi
    push rdx
    invoke put16, rdi, rdx
    pop rdx
    pop rsi
    jmp put

; get(cur, n) → место n байт; нехватка ставит .bad, тогда место — конец. Портит только rax.
get:
    mov rax, [rdi + Cur.end]
    sub rax, [rdi + Cur.p]
    cmp rsi, rax
    jbe .enough
    mov byte [rdi + Cur.bad], 1
    mov rax, [rdi + Cur.end]
    mov [rdi + Cur.p], rax
    ret
.enough:
    mov rax, [rdi + Cur.p]
    add [rdi + Cur.p], rsi
    ret

%macro getter 3 ; имя, байт, чтение
%1:
    mov esi, %2
    call get
    cmp byte [rdi + Cur.bad], 0
    jne get_nothing
    %3
    ret
%endmacro
get_nothing:
    xor eax, eax
    ret
; getN(cur) → число; портят только rax и rsi
getter get8, 1, {movzx eax, byte [rax]}
getter get16, 2, {movzx eax, word [rax]}
getter get32, 4, {mov eax, [rax]}
getter get64, 8, {mov rax, [rax]}

; alloc(размер) → место в памяти настройки
proc alloc, rbx
    lea rbx, [rdi + 7]
    and rbx, -8
    invoke room, &arena, rbx
    add [arena + Buf.len], rbx
    return
endproc

; grow(массив, n, размер элемента) → массив с местом под n + 1 элементов.
; Прибавляют по одному, поэтому переезд — на степенях двойки.
proc grow, rbx, r12, r13
    mov rax, rdi
    lea rcx, [rsi - 1]
    test rcx, rsi
    jnz .done
    mov rbx, rdi
    mov r12, rsi
    imul r12, rdx               ; r12 — сколько перенести
    lea rdi, [r12 * 2]
    test rsi, rsi
    cmovz rdi, rdx
    call alloc
    mov r13, rax
    invoke copy, r13, rbx, r12
    mov rax, r13
.done:
    return
endproc

; copy_text(байты, сколько) → строка с нулём на конце в памяти настройки
proc copy_text, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    invoke alloc, &r12 + 1
    mov r13, rax
    invoke copy, r13, rbx, r12
    mov byte [rdi], 0
    mov rax, r13
    return
endproc

; ---- Вывод ----

; print_args(буфер, образец, аргументы)
proc print_args, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    invoke room, rbx, 0
    mov rdi, rax
    mov rsi, LIMIT
    sub rsi, [rbx + Buf.len]
    invoke format, rdi, rsi, r12, r13
    add [rbx + Buf.len], rax
    return
endproc

; say_args(образец, аргументы): строка в поток ошибок
proc say_args
    local %$line, 2 * PATH
    frame
    mov rdx, rdi
    mov rcx, rsi
    invoke format, &%$line, 2 * PATH, rdx, rcx
    mov ecx, 2 * PATH - 1
    cmp rax, rcx
    cmova rax, rcx
    mov byte [%$line + rax], 10
    invoke write_all, 2, &%$line, &rax + 1
    return
endproc
die_args:
    call say_args
    mov edi, 1
; exit(код)
exit:
    sys exit_group

; ---- Хеш ----

P1 equ 0x9E3779B185EBCA87
P2 equ 0xC2B2AE3D27D4EB4F
P3 equ 0x165667B19E3779F9
P4 equ 0x85EBCA77C2B2AE63
P5 equ 0x27D4EB2F165667C5

; Одно слово полосы: rcx — P1, rdx — P2.
%macro stripe 2 ; сумма, слово
    mov rax, %2
    imul rax, rdx
    add %1, rax
    rol %1, 31
    imul %1, rcx
%endmacro
; Вливает сумму в хеш: r11 — P4.
%macro merge 1
    imul %1, rdx
    rol %1, 31
    imul %1, rcx
    xor rax, %1
    imul rax, rcx
    add rax, r11
%endmacro

; xxh64(байты, сколько, начало) → хеш
proc xxh64, rbx, r12, r13
    mov r12, rsi
    add rsi, rdi                ; rsi — конец
    mov rcx, P1
    mov rax, P5
    add rax, rdx
    cmp r12, 32
    jb .short
    mov r10, rdx                ; четыре суммы: r8, r9, r10, rbx
    mov rbx, rdx
    sub rbx, rcx
    mov rdx, P2
    lea r9, [r10 + rdx]
    lea r8, [r9 + rcx]
    lea r13, [rsi - 32]
.stripes:
    stripe r8, [rdi]
    stripe r9, [rdi + 8]
    stripe r10, [rdi + 16]
    stripe rbx, [rdi + 24]
    add rdi, 32
    cmp rdi, r13
    jbe .stripes
    mov rax, r8
    rol rax, 1
    mov r11, r9
    rol r11, 7
    add rax, r11
    mov r11, r10
    rol r11, 12
    add rax, r11
    mov r11, rbx
    rol r11, 18
    add rax, r11
    mov r11, P4
    merge r8
    merge r9
    merge r10
    merge rbx
.short:
    mov rdx, P2
    mov r11, P4
    add rax, r12
.words:
    lea r9, [rdi + 8]
    cmp r9, rsi
    ja .half
    mov r8, [rdi]
    imul r8, rdx
    rol r8, 31
    imul r8, rcx
    xor rax, r8
    rol rax, 27
    imul rax, rcx
    add rax, r11
    mov rdi, r9
    jmp .words
.half:
    mov r10, P3
    lea r9, [rdi + 4]
    cmp r9, rsi
    ja .bytes
    mov r8d, [rdi]
    imul r8, rcx
    xor rax, r8
    rol rax, 23
    imul rax, rdx
    add rax, r10
    mov rdi, r9
.bytes:
    mov r11, P5
.byte:
    cmp rdi, rsi
    jae .mix
    movzx r8d, byte [rdi]
    imul r8, r11
    xor rax, r8
    rol rax, 11
    imul rax, rcx
    inc rdi
    jmp .byte
.mix:
    mov r8, rax
    shr r8, 33
    xor rax, r8
    imul rax, rdx
    mov r8, rax
    shr r8, 29
    xor rax, r8
    imul rax, r10
    mov r8, rax
    shr r8, 32
    xor rax, r8
    return
endproc

; ---- Часы и причины ----

now_ns:
    invoke clock_now, CLOCK_REALTIME
    imul rax, rax, SECOND
    add rax, rdx
    ret
mono_ms:
    invoke clock_now, CLOCK_MONOTONIC
    imul r8, rax, 1000
    mov rax, rdx
    xor edx, edx
    mov ecx, 1000000
    div rcx
    add rax, r8
    ret

section .rodata
own_reasons:
    dq .woke, .config, .wrong, .closed, .torn, .name, .wait, .peer, .stopped, .changed
.woke: db "woke up", 0
.config: db "new config", 0
.wrong: db "wrong peer or version", 0
.closed: db "connection closed", 0
.torn: db "corrupted stream", 0
.name: db "became a directory", 0
.wait: db "waits for its contents to be deleted", 0
.peer: db "is changing at the peer", 0
.stopped: db "folder is stopped", 0
.changed: db "changed here", 0
section .text

; reason(ошибка) → строка. Портит только rax и rdi.
reason:
    lea rax, [rdi - E_WOKE]
    cmp rax, E_CHANGED - E_WOKE
    ja .kernel
    mov rax, [own_reasons + rax * 8]
    ret
.kernel:
    neg rdi
    jmp error_text

; ---- Файлы ----

; same_meta(a, b)
same_meta:
%assign at_ 0
%rep Meta_size / 8
    mov rax, [rdi + at_]
    cmp rax, [rsi + at_]
    jne .done
    %assign at_ at_ + 8
%endrep
.done:
    ret

; to_meta(Stat, Meta)
to_meta:
    xor eax, eax
    mov [rsi + Meta.size], rax
    mov [rsi + Meta.mtime], rax
    mov [rsi + Meta.ino], rax
    mov [rsi + Meta.mode], rax  ; вместе с kind и заполнением
    mov eax, [rdi + Stat.mode]
    mov ecx, eax
    and ecx, S_IFMT
    and eax, 0o777
    mov [rsi + Meta.mode], ax
    cmp ecx, S_IFREG
    je .file
    cmp ecx, S_IFLNK
    je .link
    cmp ecx, S_IFDIR
    mov eax, K_DIR
    mov ecx, K_OTHER
    cmovne eax, ecx
    mov [rsi + Meta.kind], al
    ret
.link:
    mov word [rsi + Meta.mode], 0o777
    mov byte [rsi + Meta.kind], K_LINK
    ret
.file:
    mov byte [rsi + Meta.kind], K_FILE
    mov rax, [rdi + Stat.size]
    mov [rsi + Meta.size], rax
    mov rax, [rdi + Stat.ino]
    mov [rsi + Meta.ino], rax
    imul rax, [rdi + Stat.mtime], SECOND
    add rax, [rdi + Stat.mtime_nsec]
    mov [rsi + Meta.mtime], rax
    ret

; open_under(корень, путь в нём) → каталог; ниже корня по симлинкам не проходит.
proc open_under, rbx, r12
    local %$how, 24
    frame
    mov r12, rsi
    mov rsi, rdi
    sys openat, AT_FDCWD, rsi, OPEN_DIR, 0
    test rax, rax
    js .done
    cmp byte [r12], 0
    je .done
    mov rbx, rax
    mov qword [%$how], OPEN_DIR
    mov qword [%$how + 8], 0
    mov qword [%$how + 16], RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH
    sys openat2, rbx, r12, &%$how, 24
    mov rdi, rbx
    mov rbx, rax
    sys close
    mov rax, rbx
.done:
    return
endproc

; stat_at(каталог, имя, Meta) → 0 или ошибка
proc stat_at, rbx
    local %$st, Stat_size
    frame
    mov rbx, rdx
    sys newfstatat, rdi, rsi, &%$st, AT_SYMLINK_NOFOLLOW
    test rax, rax
    js .done
    invoke to_meta, &%$st, rbx
    xor eax, eax
.done:
    return
endproc
; stat_fd(файл, Meta) → 0 или ошибка
proc stat_fd, rbx
    local %$st, Stat_size
    frame
    mov rbx, rsi
    sys fstat, rdi, &%$st
    test rax, rax
    js .done
    invoke to_meta, &%$st, rbx
    xor eax, eax
.done:
    return
endproc

; set_mtime(каталог, имя или 0, время): без имени — сам каталог или файл.
proc set_mtime
    local %$times, 32
    frame
    mov r8, rdx
    mov qword [%$times], 0
    ; Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    mov qword [%$times + 8], UTIME_NOW
    mov rax, r8
    mov ecx, SECOND
    call floor_div
    mov [%$times + 16], rax
    mov [%$times + 24], rdx
    xor r10d, r10d
    mov eax, AT_SYMLINK_NOFOLLOW
    test rsi, rsi
    cmovnz r10d, eax
    sys utimensat, rdi, rsi, &%$times, r10
    return
endproc

; rax / rcx с округлением вниз: rax — частное, rdx — остаток от нуля до rcx. Больше ничего не портит.
floor_div:
    cqo
    idiv rcx
    test rdx, rdx
    jns .done
    dec rax
    add rdx, rcx
.done:
    ret

; pread_all(файл, куда, сколько, место) → сколько прочлось или ошибка
proc pread_all, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d
.next:
    cmp r15, r13
    jae .done
    mov rdx, r13
    sub rdx, r15
    sys pread64, rbx, &r12 + r15, rdx, &r14 + r15
    test rax, rax
    js .failed
    jz .done
    add r15, rax
    jmp .next
.done:
    mov rax, r15
.failed:
    return
endproc

; pwrite_all(файл, что, сколько, место) → 0 или ошибка
proc pwrite_all, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
.next:
    test r13, r13
    jz .done
    sys pwrite64, rbx, r12, r13, r14
    test rax, rax
    js .failed
    add r12, rax
    add r14, rax
    sub r13, rax
    jmp .next
.done:
    xor eax, eax
.failed:
    return
endproc

; write_all(файл, что, сколько) → 0 или ошибка
proc write_all, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.next:
    test r13, r13
    jz .done
    sys write, rbx, r12, r13
    cmp rax, -EINTR
    je .next
    test rax, rax
    js .failed
    add r12, rax
    sub r13, rax
    jmp .next
.done:
    xor eax, eax
.failed:
    return
endproc

; copy_data(откуда, куда, сколько) → 0 или ошибка: копирует ядро, на btrfs — общими экстентами.
proc copy_data, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
.next:
    test r13, r13
    jle .done
    mov r8d, 1 << 30
    cmp r8, r13
    cmova r8, r13
    sys copy_file_range, rbx, 0, r12, 0, r8, 0
    test rax, rax
    js .failed
    jz .done
    sub r13, rax
    jmp .next
.done:
    xor eax, eax
.failed:
    return
endproc

; make_parents(путь): каталоги над ним
proc make_parents, rbx
    local %$path, 2 * PATH
    frame
    mov rbx, rdi
    text &%$path, 2 * PATH, "%s", rbx
    lea rbx, [%$path + 1]
.next:
    invoke upto, rbx, '/'
    add rbx, rax
    cmp byte [rbx], 0
    je .done
    mov byte [rbx], 0
    sys mkdirat, AT_FDCWD, &%$path, 0o755
    mov byte [rbx], '/'
    inc rbx
    jmp .next
.done:
    return
endproc

; read_file(путь, буфер) → 0 или ошибка
proc read_file, rbx, r12, r13
    mov rbx, rsi
    mov r12, rdi
    invoke room, rbx, 0
    sys openat, AT_FDCWD, r12, O_RDONLY | O_CLOEXEC, 0
    test rax, rax
    js .done
    mov r12, rax
.next:
    mov rsi, [rbx + Buf.p]
    add rsi, [rbx + Buf.len]
    sys read, r12, rsi, 1 << 20
    test rax, rax
    jle .end
    add [rbx + Buf.len], rax
    jmp .next
.end:
    mov r13, rax
    sys close, r12
    mov rax, r13
.done:
    return
endproc
