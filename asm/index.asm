; Дерево всех папок в плоских массивах и его журнал на диске.

MOST_ENTRIES equ 1 << 27

section .bss
alignb 8
ents: resq 1
nents: resq 1
last_seq: resq 1
names: resb Buf_size            ; имена и цели симлинков, каждая строка с нулём на конце
table: resq 1                   ; номера записей по хешу родителя и имени
slots: resq 1
; Каталог прошлого пути для intern_path, вместе с последним `/`
near_from: resq 1
near_id: resq 1
near_len: resq 1
near_path: resb PATH

section .text

; same_target(запись, цель, длина)
proc same_target, rbx, r12
    mov rbx, rsi
    mov r12, rdx
    call target_of
    cmp rdx, r12
    jne .done
    invoke same_bytes, rax, rbx, rdx
.done:
    return
endproc

; target_of(запись) → rax — цель симлинка, rdx — её длина; у остального — пусто. Больше ничего не портит.
target_of:
    load rax, ""
    xor edx, edx
    cmp byte [rdi + Entry.kind], K_LINK
    jne .done
    cmp byte [rdi + Entry.state], LIVE
    jne .done
    mov rax, [names + Buf.p]
    add rax, [rdi + Entry.mtime]
    mov rdx, [rdi + Entry.size]
.done:
    ret

; add_name(строка, длина) → её место в names
proc add_name, rbx
    mov rbx, [names + Buf.len]
    lea rax, [rbx + rsi]
    mov ecx, NIL
    cmp rax, rcx
    jae .full
    mov rdx, rsi
    mov rsi, rdi
    invoke put, &names
    invoke put8, rdi, 0
    mov rax, rbx
    return
.full:
    die "too many names"
endproc

; push_entry(родитель, имя, длина) → номер
proc push_entry, rbx, r12, r13, r14
    mov rbx, rdi
    mov r13, rsi
    mov r14, rdx
    mov r12, [nents]
    cmp qword [ents], 0
    jne .reserved
    invoke reserve, Entry_size * MOST_ENTRIES
    mov [ents], rax
.reserved:
    cmp r12, MOST_ENTRIES
    je .full
    invoke add_name, r13, r14
    entry rdx, r12              ; память ещё не тронута, в ней нули
    mov [rdx + Entry.name], eax
    mov [rdx + Entry.name_len], r14b
    mov [rdx + Entry.parent], ebx
    mov eax, NIL
    mov [rdx + Entry.next], eax
    mov [rdx + Entry.child], eax
    mov dword [rdx + Entry.wd], -1
    inc qword [nents]
    mov rax, r12
    return
.full:
    die "too many files"
endproc

add_root:
    invoke push_entry, [nents], "", 0
    entry rdx, rax
    mov byte [rdx + Entry.kind], K_DIR
    mov byte [rdx + Entry.state], LIVE
    ret

; name_hash(имя, длина, родитель) → хеш; живёт только в памяти, поэтому может быть любым.
name_hash:
    mov r8, P1
    mov r9, P3
    mov r11, rdx
    imul r11, r8
    add r11, rsi
.next:
    cmp rsi, 16
    jbe .last
    mov rax, [rdi]
    xor rax, r9
    xor r11, [rdi + 8]
    mul r11
    mov r11, rax
    xor r11, rdx
    add rdi, 16
    sub rsi, 16
    jmp .next
.last:
    ; Два куска перекрываются, зато хвост не идёт по байту.
    cmp esi, 8
    jb .half
    mov rax, [rdi]
    xor r11, [rdi + rsi - 8]
    jmp .mix
.half:
    cmp esi, 4
    jb .bytes
    mov eax, [rdi]
    mov ecx, [rdi + rsi - 4]
    xor r11, rcx
    jmp .mix
.bytes:
    xor eax, eax
    test esi, esi
    jz .mix
    mov al, [rdi]
    movzx ecx, byte [rdi + rsi - 1]
    shl ecx, 8
    or eax, ecx
    shr esi, 1
    movzx ecx, byte [rdi + rsi]
    shl ecx, 16
    or eax, ecx
.mix:
    xor rax, r9
    mul r11
    xor rax, rdx
    mul r8
    xor rax, rdx
    ret

; В table рядом с номером, в его свободных старших битах, — метка хеша: чужие записи по ней отсеиваются без чтения.
TAG_AT equ 28
IDS equ (1 << TAG_AT) - 1

; slot(родитель, имя, длина) → rax — место в table: там номер с меткой или NIL, если имени нет; edx — метка
proc slot, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    invoke name_hash, r12, r13, rbx
    mov r14, rax
    shr rax, 60
    shl eax, TAG_AT
    mov r15d, eax               ; r15 — метка
.next:
    mov rcx, [slots]
    dec rcx
    and rcx, r14
    shl rcx, 2
    add rcx, [table]
    mov edx, [rcx]
    cmp edx, NIL
    je .done
    xor edx, r15d
    cmp edx, IDS
    ja .step
    entry rdx, rdx
    cmp [rdx + Entry.parent], ebx
    jne .step
    movzx eax, byte [rdx + Entry.name_len]
    cmp rax, r13
    jne .step
    name_at rdi, rdx
    invoke same_bytes, rdi, r12, r13
    je .done
.step:
    inc r14
    jmp .next
.done:
    mov rax, rcx
    mov edx, r15d
    return
endproc

; find_child(родитель, имя, длина) → номер; NIL, если такого имени ещё не встречалось
find_child:
    mov eax, NIL
    cmp qword [slots], 0
    je .done
    call slot
    mov eax, [rax]
    cmp eax, NIL
    je .done
    and eax, IDS
.done:
    ret

; intern(родитель, имя, длина) → номер, если надо — новый
proc intern, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, [nents]
    add rax, rax
    cmp rax, [slots]
    jb .search

    mov r14, [slots]
    add r14, r14
    mov eax, 1024
    cmovz r14, rax
    mov [slots], r14
    cmp qword [table], 0
    jne .rehash
    invoke reserve, 4 << 28
    mov [table], rax
.rehash:
    lea rdx, [r14 * 4]
    invoke fill, [table], 0xff, rdx
    xor r14d, r14d
.entry:
    cmp r14, [nents]
    jae .search
    entry rcx, r14
    mov edx, [rcx + Entry.parent]
    cmp edx, r14d
    je .step
    name_at rdi, rcx
    movzx esi, byte [rcx + Entry.name_len]
    call name_hash
    mov rdx, rax
    shr rdx, 60
    shl edx, TAG_AT
    or edx, r14d
    ; Имена здесь разные, поэтому сверять их незачем.
    mov rsi, [table]
.probe:
    mov rcx, [slots]
    dec rcx
    and rcx, rax
    inc rax
    cmp dword [rsi + rcx * 4], NIL
    jne .probe
    mov [rsi + rcx * 4], edx
.step:
    inc r14
    jmp .entry

.search:
    invoke slot, rbx, r12, r13
    mov r14, rax
    mov eax, [r14]
    cmp eax, NIL
    je .new
    and eax, IDS
    return
.new:
    push rdx
    invoke push_entry, rbx, r12, r13
    pop rdx
    or edx, eax
    mov [r14], edx
    entry rcx, rbx
    entry rdx, rax
    mov r8d, [rcx + Entry.child]
    mov [rdx + Entry.next], r8d
    mov [rcx + Entry.child], eax
    return
endproc

; intern_path(от какой записи, путь, длина) → номер
proc intern_path, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    lea r13, [rsi + rdx]
    mov r14, rsi
    mov r15, rdi
    ; Пути идут каталогами подряд.
    mov rcx, [near_len]
    test rcx, rcx
    jz .next
    cmp rcx, rdx
    jae .next
    cmp rdi, [near_from]
    jne .next
    invoke same_bytes, rsi, &near_path, rcx
    jne .next
    mov rbx, [near_id]
    add r12, rcx
.next:
    mov rdx, r13
    sub rdx, r12
    invoke find, r12, '/', rdx
    test rax, rax
    jz .last
    mov qword [near_len], 0
    lea rcx, [rax + 1]
    push rcx
    sub rax, r12
    invoke intern, rbx, r12, rax
    mov rbx, rax
    pop r12
    jmp .next
.last:
    mov rdx, r12
    sub rdx, r14
    cmp qword [near_len], 0
    jne .near
    cmp rdx, PATH
    ja .near
    mov [near_len], rdx
    mov [near_from], r15
    mov [near_id], rbx
    invoke copy, &near_path, r14, rdx
.near:
    sub r13, r12
    invoke intern, rbx, r12, r13
    return
endproc

; root_of(номер) → номер корня, он же номер папки. Портит только rax и rcx.
root_of:
    mov rcx, rdi
.up:
    mov eax, ecx
    entry rcx, rax
    mov ecx, [rcx + Entry.parent]
    cmp ecx, eax
    jne .up
    ret

; path_of(номер, куда) → длина пути от корня папки; в индекс не попадают пути длиннее PATH.
proc path_of, rbx, r12, r13
    mov r12, rsi                ; r12 — начало, r13 — место за последней записанной частью
    mov ebx, edi
    xor eax, eax
.measure:
    entry rdx, rdi
    mov ecx, [rdx + Entry.parent]
    cmp ecx, edi
    je .measured
    movzx edx, byte [rdx + Entry.name_len]
    lea rax, [rax + rdx + 1]
    mov edi, ecx
    jmp .measure
.measured:
    cmp rax, 1
    adc rax, -1                 ; у последней части `/` нет
    lea r13, [r12 + rax]
    mov byte [r13], 0
    mov r8, rax
.part:
    entry rdx, rbx
    mov ebx, [rdx + Entry.parent]
    cmp r13, r12
    jbe .done
    movzx ecx, byte [rdx + Entry.name_len]
    sub r13, rcx
    name_at rsi, rdx
    mov rdi, r13
    rep movsb
    cmp r13, r12
    jbe .done
    dec r13
    mov byte [r13], '/'
    jmp .part
.done:
    mov rax, r8
    return
endproc

; set_entry(запись, состояние, Meta, цель, длина цели)
proc set_entry, rbx
    mov rbx, rdi
    mov [rbx + Entry.state], sil
    mov ax, [rdx + Meta.mode]
    mov [rbx + Entry.mode], ax
    mov rax, [rdx + Meta.size]
    mov [rbx + Entry.size], rax
    mov rax, [rdx + Meta.mtime]
    mov [rbx + Entry.mtime], rax
    mov rax, [rdx + Meta.ino]
    mov [rbx + Entry.ino], rax
    mov al, [rdx + Meta.kind]
    mov [rbx + Entry.kind], al
    cmp al, K_LINK
    jne .done
    cmp sil, LIVE
    jne .done
    mov [rbx + Entry.size], r8
    invoke add_name, rcx, r8
    mov [rbx + Entry.mtime], rax
.done:
    return
endproc

; meta_of(запись, Meta): то же, что вернёт stat_at, если файл на диске не трогали
meta_of:
    xor eax, eax
    mov [rsi + Meta.ino], rax
    mov [rsi + Meta.size], rax
    mov [rsi + Meta.mtime], rax
    mov [rsi + Meta.mode], rax  ; вместе с kind и заполнением
    mov ax, [rdi + Entry.mode]
    and eax, 0xffff & ~(SWAPPED | TOUCHED)
    mov [rsi + Meta.mode], ax
    mov al, [rdi + Entry.kind]
    mov [rsi + Meta.kind], al
    cmp al, K_FILE
    jne .not_file
    mov rcx, [rdi + Entry.ino]
    mov [rsi + Meta.ino], rcx
.not_file:
    cmp al, K_LINK
    jne .sized
    cmp byte [rdi + Entry.state], DEAD
    jne .done
.sized:
    mov rcx, [rdi + Entry.size]
    mov [rsi + Meta.size], rcx
    mov rcx, [rdi + Entry.mtime]
    mov [rsi + Meta.mtime], rcx
.done:
    ret

; encode(Buf, номер): запись в том виде, в каком она идёт по сети и в журнал
proc encode, rbx, r12, r13
    local %$path, PATH
    local %$m, Meta_size
    frame
    mov rbx, rdi
    mov r13, rsi
    entry r12, r13
    invoke root_of, r13
    invoke put16, rbx, rax
    invoke put8, rbx, byte [r12 + Entry.state]
    invoke put8, rbx, byte [r12 + Entry.kind]
    movzx eax, word [r12 + Entry.mode]
    and eax, ~TOUCHED
    invoke put16, rbx, rax
    invoke meta_of, r12, &%$m
    invoke put64, rbx, [%$m + Meta.size]
    invoke put64, rbx, [%$m + Meta.mtime]
    invoke put64, rbx, [r12 + Entry.ver]
    invoke put64, rbx, [r12 + Entry.seq]
    invoke path_of, r13, &%$path
    invoke put_text, rbx, &%$path, rax
    invoke target_of, r12
    invoke put_text, rbx, rax, rdx
    return
endproc

; get_rec(Cur, Rec)
proc get_rec, rbx, r12
    mov rbx, rdi
    mov r12, rsi
    call get16
    mov [r12 + Rec.folder], eax
    call get8
    mov [r12 + Rec.state], eax
    call get8
    mov qword [r12 + Rec.m + Meta.mode], 0
    mov [r12 + Rec.m + Meta.kind], al
    call get16
    mov [r12 + Rec.m + Meta.mode], ax
    call get64
    mov [r12 + Rec.m + Meta.size], rax
    call get64
    mov [r12 + Rec.m + Meta.mtime], rax
    mov qword [r12 + Rec.m + Meta.ino], 0
    call get64
    mov [r12 + Rec.ver], rax
    call get64
    mov [r12 + Rec.seq], rax
    call get16
    mov [r12 + Rec.path_len], rax
    invoke get, rbx, rax
    mov [r12 + Rec.path], rax
    call get16
    mov [r12 + Rec.target_len], rax
    invoke get, rbx, rax
    mov [r12 + Rec.target], rax
    return
endproc

; ---- Журнал ----
; Без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.

TOMBSTONE equ 30 * 86400 * SECOND

section .rodata
magic: db `mini-sync journal 1\n`
MAGIC_LEN equ $ - magic

section .data
jfd: dq -1

section .bss
jpath: resq 1
jbuf: resb Buf_size
jsize: resq 1
jbase: resq 1                   ; размер после последнего сжатия
epoch: resq 1
; Чей индекс и до какого номера уже применён.
peer_epoch: resq 1
peer_seq: resq 1
rules_hash: resq 1              ; хеш папок и правил, при которых он применялся
boot: resq 1                    ; загрузка системы, при которой журнал пишется
journal_folders: resd 1 << 16   ; номера папок в журнале — от того запуска, который его писал

section .text

; seal(вид) → место начатой записи; sealed(место) вписывает её длину и сумму.
proc seal, rbx, r12
    mov r12, rdi
    mov rbx, [jbuf + Buf.len]
    invoke put64, &jbuf, 0
    invoke put8, rdi, r12
    mov rax, rbx
    return
endproc
proc sealed, rbx, r12
    mov rbx, [jbuf + Buf.p]
    add rbx, rdi
    mov r12, [jbuf + Buf.len]
    sub r12, rdi
    sub r12, 8
    invoke xxh64, &rbx + 8, r12, 0
    mov [rbx], r12d
    mov [rbx + 4], eax
    return
endproc

; log_pair(вид, число, число)
proc log_pair, rbx, r12, r13
    mov r12, rsi
    mov r13, rdx
    call seal
    mov rbx, rax
    invoke put64, &jbuf, r12
    invoke put64, rdi, r13
    invoke sealed, rbx
    return
endproc

log_head:
    push rbx
    invoke seal, 'H'
    mov rbx, rax
    invoke put64, &jbuf, [epoch]
    invoke put64, rdi, [rules_hash]
    invoke put64, rdi, [boot]
    invoke sealed, rbx
    pop rbx
    ret

; log_entry(номер)
proc log_entry, rbx, r12
    mov r12, rdi
    invoke seal, 'E'
    mov rbx, rax
    invoke encode, &jbuf, r12
    entry rcx, r12
    invoke put64, &jbuf, [rcx + Entry.ino]
    invoke sealed, rbx
    return
endproc

; set_seen(чей индекс, до какого номера)
set_seen:
    cmp rdi, [peer_epoch]
    jne .new
    cmp rsi, [peer_seq]
    je .done
.new:
    mov [peer_epoch], rdi
    mov [peer_seq], rsi
    mov rdx, rsi
    mov rsi, rdi
    invoke log_pair, 'S'
.done:
    ret

; set_rules_hash(хеш): при других папках или правилах индекс пира нужен заново, пропущенное раньше не хранится.
set_rules_hash:
    cmp rdi, [rules_hash]
    je .done
    mov [rules_hash], rdi
    call log_head
    invoke set_seen, 0, 0
.done:
    ret

save:
    cmp qword [jbuf + Buf.len], 0
    je .done
    invoke write_all, [jfd], [jbuf + Buf.p], [jbuf + Buf.len]
    test rax, rax
    js cannot_write
    mov rax, [jbuf + Buf.len]
    add [jsize], rax
    invoke clear, &jbuf
.done:
    ret
; Дальше индекс разошёлся бы с диском.
cannot_write:
    die "cannot write the journal: %m", rax

; append_to(путь) → файл
proc append_to, rbx
    mov rbx, rdi
    sys openat, AT_FDCWD, rbx, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644
    test rax, rax
    js .failed
    return
.failed:
    die "%s: %m", rbx, rax
endproc

; compact(до какого номера наш индекс применил пир): старые удаления, о которых он знает, не нужны.
proc compact, rbx, r12, r13, r14
    local %$new, 2 * PATH
    frame
    mov r12, rdi
    text &%$new, 2 * PATH, "%s.new", [jpath]
    sys unlinkat, AT_FDCWD, &%$new, 0
    cmp qword [jfd], 0
    jl .open
    sys close, [jfd]
.open:
    invoke append_to, &%$new
    mov [jfd], rax
    mov qword [jbuf + Buf.len], 0
    mov qword [jsize], 0
    invoke put, &jbuf, &magic, MAGIC_LEN
    call log_head
    invoke log_pair, 'S', [peer_epoch], [peer_seq]
    xor ebx, ebx
.folder:
    cmp rbx, [nfolders]
    jae .entries
    invoke seal, 'F'
    mov r13, rax
    folder rax, rbx
    mov rdi, [rax + Folder.name]
    call str_len
    mov rsi, rdi
    invoke put, &jbuf, rsi, rax
    invoke sealed, r13
    inc rbx
    jmp .folder
.entries:
    call now_ns
    mov r14, TOMBSTONE
    sub rax, r14
    mov r14, rax                ; r14 — удалённое раньше этого забывается
.entry:
    cmp rbx, [nents]
    jae .written
    entry rax, rbx
    cmp qword [rax + Entry.ver], 0
    je .step
    cmp byte [rax + Entry.state], DEAD
    jne .keep
    cmp [rax + Entry.mtime], r14
    jge .keep
    cmp [rax + Entry.seq], r12
    jbe .step
.keep:
    invoke log_entry, rbx
    cmp qword [jbuf + Buf.len], 1 << 20
    jbe .step
    call save
.step:
    inc rbx
    jmp .entry
.written:
    call save
    ; Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
    sys syncfs, [jfd]
    test rax, rax
    js cannot_write
    sys renameat2, AT_FDCWD, &%$new, AT_FDCWD, [jpath], 0
    test rax, rax
    js cannot_write
    mov rax, [jsize]
    mov [jbase], rax
    return
endproc

; Не пора ли сжать журнал
bloated:
    mov rcx, [jbase]
    lea rcx, [rcx * 2 + (16 << 20)]
    xor eax, eax
    cmp [jsize], rcx
    seta al
    ret

; same_folder(имя, длина) → номер папки с таким именем или -1
proc same_folder, rbx, r12, r13
    mov r12, rdi
    mov r13, rsi
    mov rbx, [nfolders]
.next:
    dec rbx
    js .done
    folder rax, rbx
    invoke same_as, [rax + Folder.name], r12, r13
    jne .next
.done:
    mov rax, rbx
    return
endproc

; open_journal(путь)
proc open_journal, rbx, r12, r13, r14, r15
    local %$data, Buf_size
    local %$c, Cur_size
    local %$body, Cur_size
    local %$rec, Rec_size
    local %$live                ; сколько байт журнала ещё нужно
    local %$broken              ; обрыв или другие номера папок
    local %$written             ; при какой загрузке журнал писался
    frame
    mov [jpath], rdi
    mov qword [%$data + Buf.p], 0
    mov qword [%$data + Buf.len], 0
    invoke read_file, "/proc/sys/kernel/random/boot_id", &%$data
    invoke xxh64, [%$data + Buf.p], [%$data + Buf.len], 0
    mov [boot], rax
    mov qword [%$data + Buf.len], 0
    invoke read_file, [jpath], &%$data
    xor r13d, r13d              ; r13 — сколько папок в журнале
    mov [%$written], r13
    mov [%$live], r13
    mov [%$broken], r13
    mov [%$c + Cur.bad], r13
    mov rax, [%$data + Buf.p]
    mov rdx, [%$data + Buf.len]
    lea rcx, [rax + rdx]
    mov [%$c + Cur.end], rcx
    mov [%$c + Cur.p], rcx
    cmp rdx, MAGIC_LEN
    jb .next
    mov rbx, rax
    invoke same_bytes, rbx, &magic, MAGIC_LEN
    jne .next
    add rbx, MAGIC_LEN
    mov [%$c + Cur.p], rbx

.next:
    lea rdi, [%$c]
    mov rax, [rdi + Cur.p]
    cmp rax, [rdi + Cur.end]
    je .end
    call get32
    mov r14, rax                ; r14 — длина записи
    call get32
    mov r15, rax                ; r15 — её сумма
    invoke get, rdi, r14
    mov rbx, rax                ; rbx — сама запись
    cmp byte [%$c + Cur.bad], 0
    jne .torn
    test r14, r14
    jz .torn
    invoke xxh64, rbx, r14, 0
    cmp eax, r15d
    jne .torn
    lea rax, [rbx + 1]
    mov [%$body + Cur.p], rax
    lea rax, [rbx + r14]
    mov [%$body + Cur.end], rax
    mov qword [%$body + Cur.bad], 0
    lea rdi, [%$body]
    mov al, [rbx]
    cmp al, 'H'
    je .hash
    cmp al, 'S'
    je .seen
    cmp al, 'F'
    je .folder

    invoke get_rec, rdi, &%$rec
    lea rdi, [%$body]
    mov rax, [rdi + Cur.p]
    cmp rax, [rdi + Cur.end]
    je .no_ino                  ; журнал прежних версий кончается раньше
    call get64
    mov [%$rec + Rec.m + Meta.ino], rax
.no_ino:
    mov rax, [%$rec + Rec.seq]
    cmp rax, [last_seq]
    jbe .numbered
    mov [last_seq], rax
.numbered:
    mov eax, [%$rec + Rec.folder]
    cmp rax, r13
    jae .next
    mov edi, [journal_folders + rax * 4]
    test edi, edi
    js .next
    mov rdx, [%$rec + Rec.path_len]
    cmp rdx, PATH
    jae .next
    invoke intern_path, rdi, [%$rec + Rec.path], rdx
    entry rbx, rax
    cmp byte [rbx + Entry.state], ABSENT
    jne .known
    add [%$live], r14
.known:
    invoke set_entry, rbx, dword [%$rec + Rec.state], &%$rec + Rec.m, [%$rec + Rec.target], [%$rec + Rec.target_len]
    mov rax, [%$rec + Rec.ver]
    mov [rbx + Entry.ver], rax
    mov rax, [%$rec + Rec.seq]
    mov [rbx + Entry.seq], rax
    jmp .next
.hash:
    call get64
    mov [epoch], rax
    call get64
    mov [rules_hash], rax
    xor eax, eax                ; журнал прежних версий кончается раньше
    mov rcx, [rdi + Cur.p]
    cmp rcx, [rdi + Cur.end]
    je .written_at
    call get64
.written_at:
    mov [%$written], rax
    jmp .next
.seen:
    call get64
    mov [peer_epoch], rax
    call get64
    mov [peer_seq], rax
    jmp .next
.folder:
    lea rsi, [r14 - 1]
    invoke same_folder, &rbx + 1, rsi
    mov [journal_folders + r13 * 4], eax
    cmp rax, r13
    je .same_number
    mov byte [%$broken], 1
.same_number:
    inc r13
    jmp .next

.torn:
    mov byte [%$broken], 1
.end:
    mov rbx, [%$data + Buf.len]
    mov [jsize], rbx
    mov [jbase], rbx
    invoke free_buf, &%$data
    ; Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
    mov rax, [boot]
    cmp rax, [%$written]
    je .numbered_well
    call now_ns
    mov [epoch], rax
.numbered_well:
    ; Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
    cmp byte [%$broken], 0
    jne .rewrite
    cmp r13, [nfolders]
    jne .rewrite
    mov rax, [%$live]
    add rax, rax
    cmp rax, rbx
    jb .rewrite
    invoke append_to, [jpath]
    mov [jfd], rax
    mov rax, [boot]
    cmp rax, [%$written]
    je .opened
    call log_head
.opened:
    return
.rewrite:
    invoke compact, 0
    return
endproc
