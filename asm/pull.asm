; Приём: что взять у пира и как поставить на место, не потеряв здешнее.

; С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
SYNCFS_FROM equ 32
; Одновременные fsync складываются, и syncfs обгоняет их позже.
TOGETHER_FROM equ 3
TOGETHER_MOST equ 128

; Чем больше пачка, тем реже syncfs, но каждый файл в ней держит дескриптор, а их обычно не больше 1024.
BATCH_MOST equ 4 * BATCH
FILES_FOR_MOST equ 4 * BATCH_MOST
RLIMIT_NOFILE equ 7

; Сколько просить вперёд: .git и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
AHEAD equ 64 << 20
AHEAD_LATE equ 8 << 20
; Дольше принятое не лежит под временным именем, даже если пачка не набралась, мс.
COMMIT_EVERY equ 250

SKIP equ 0
ADOPT equ 1
TAKE equ 2
CONFLICT equ 3

; Временный файл: чей он и его дескриптор
struc Temp
    .need resd 1
    .fd resd 1
endstruc

section .data
align 4, db 0
temp: dd 0, -1                  ; тот, что принимается сейчас
partial_id: dd 0                ; файл, недокачанный до обрыва
partial_fd: dd -1
align 8, db 0
batch: dq BATCH               ; сколько файлов просить сразу

section .bss
alignb 8
partial_name: resb 48
temp_text: resb 48
needs: resq 1
nneeds: resq 1
open_needs: resq 1
next_need: resq 1               ; каталоги, ссылки и .git идут по порядку, отсюда
late: resb Buf_size             ; остальные файлы — после них и с конца: там самое свежее
dels: resb Buf_size
git_dels: resb Buf_size
gone: resq 1                    ; удалённые пиром файлы по размеру и mtime
ngone: resq 1
gone_slots: resq 1
targets: resb Buf_size
nasked: resq 1
asked: resd BATCH_MOST          ; запрошенное, на что ответ ещё не кончился
asked_bytes: resq 1
ready_bytes: resq 1
ready_at: resq 1                ; с какого времени ready ждёт
nready: resq 1
ready: resb 2 * BATCH_MOST * Temp_size
rest: resb 2 * BATCH_MOST * Temp_size
synced: resq 2 * BATCH_MOST
pushed: resb 1                  ; пришло без запроса, большой файл впереди него не задержит
git_too: resb 1                 ; в пачке есть файлы git

section .text

init_pull:
    reserve_for needs, 1 << 34
    ret

allow_more_files:
    sub rsp, 16
    sys prlimit64, 0, RLIMIT_NOFILE, 0, rsp
    test rax, rax
    js .done
    cmp qword [rsp + 8], FILES_FOR_MOST
    jb .done
    cmp qword [rsp], FILES_FOR_MOST
    jae .enough
    mov qword [rsp], FILES_FOR_MOST
    sys prlimit64, 0, RLIMIT_NOFILE, rsp, 0
    test rax, rax
    js .done
.enough:
    mov qword [batch], BATCH_MOST
.done:
    add rsp, 16
    ret

; ---- Что делать с объявленным ----

; plan(номер, удалён ли, Meta, адрес версии, цель, её длина) → SKIP, ADOPT, TAKE или CONFLICT
proc plan, rbx, r12, r13, r14, r15
    local %$mine, Meta_size
    frame
    entry rbx, rdi
    mov r12d, esi
    mov r13, rdx
    mov r14, [rcx]              ; r14 — обе версии пира, младшая половина — первая
    cmp byte [rbx + Entry.state], HIDDEN
    je .skip
    mov eax, [rbx + Entry.ver]
    mov ecx, [rbx + Entry.ver + 4]
    mov rdx, r14
    shr rdx, 32
    cmp r14d, eax
    ja .new
    cmp edx, ecx
    jbe .skip
.new:
    xor r15d, r15d              ; r15 — всё наше пир уже видел
    cmp eax, r14d
    ja .seen
    cmp ecx, edx
    setbe r15b
.seen:
    cmp byte [rbx + Entry.state], ABSENT
    je .take
    push r8
    push r9
    invoke meta_of, rbx, &%$mine
    pop rdx
    pop rsi
    cmp byte [rbx + Entry.state], DEAD
    jne .live
    test r12d, r12d
    jnz .adopt
    jmp .take
.live:
    test r12d, r12d
    jnz .versions
    invoke same_target, rbx, rsi, rdx
    jne .versions
    mov rax, [r13 + Meta.ino]
    mov [%$mine + Meta.ino], rax
    invoke same_meta, &%$mine, r13
    jne .versions
    cmp byte [r13 + Meta.kind], K_FILE
    jne .adopt
    ; Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
    mov rax, [r13 + Meta.mtime]
    mov ecx, SECOND
    call floor_div
    test rdx, rdx
    jnz .adopt
.versions:
    test r15d, r15d
    jnz .take
    test r12d, r12d
    jnz .skip

    ; Обе стороны обязаны выбрать одного победителя.
    cmp byte [r13 + Meta.kind], K_DIR
    sete al
    cmp byte [%$mine + Meta.kind], K_DIR
    sete cl
    cmp al, cl
    ja .conflict
    jb .skip
    mov rax, [r13 + Meta.mtime]
    cmp rax, [%$mine + Meta.mtime]
    jg .conflict
    jl .skip
    mov rax, [r13 + Meta.size]
    cmp rax, [%$mine + Meta.size]
    ja .conflict
    jb .skip
    cmp r14d, [rbx + Entry.ver]
    ja .conflict
    jb .skip
    shr r14, 32
    cmp r14d, [rbx + Entry.ver + 4]
    ja .conflict
.skip:
    mov eax, SKIP
    return
.adopt:
    mov eax, ADOPT
    return
.take:
    mov eax, TAKE
    return
.conflict:
    mov eax, CONFLICT
    return
endproc

; need_target(Need) → rax — цель симлинка, rdx — её длина. Больше ничего не портит.
need_target:
    mov eax, [rdi + Need.target]
    add rax, [targets + Buf.p]
    mov edx, [rdi + Need.target_len]
    ret

; plan_need(Need) → то же, что plan
plan_need:
    call need_target
    mov r8, rax
    mov r9, rdx
    mov rax, rdi
    invoke plan, dword [rax + Need.id], byte [rax + Need.dead], &rax + Need.m, &rax + Need.ver
    ret

; settle_version(номер, версии)
settle_version:
    entry rcx, rdi
    mov eax, esi
    cmp eax, [rcx + Entry.ver]
    jbe .second
    mov [rcx + Entry.ver], eax
.second:
    mov rax, rsi
    shr rax, 32
    cmp eax, [rcx + Entry.ver + 4]
    jbe .both
    mov [rcx + Entry.ver + 4], eax
.both:
    cmp [rcx + Entry.ver], rsi
    jne announce
    mov qword [rcx + Entry.seq], 0
    jmp log_entry

; fits(путь, длина) → можно ли такому быть в папке
proc fits, rbx, r12, r13
    mov rbx, rdi
    lea r12, [rdi + rsi]
    dec rsi
    cmp rsi, PATH - 1
    jae .no
    lea rdx, [rsi + 1]
    invoke find, rbx, 0, rdx
    test rax, rax
    jnz .no
.part:
    mov rdx, r12
    sub rdx, rbx
    invoke find, rbx, '/', rdx
    mov r13, rax                ; r13 — `/` после этой части или 0
    test rax, rax
    cmovz rax, r12
    mov rsi, rax
    sub rsi, rbx
    lea rax, [rsi - 1]
    cmp rax, 254
    ja .no
    invoke is_dots, rbx, rsi
    je .no
    invoke is_temp, rbx, rsi
    test eax, eax
    jnz .no
    lea rbx, [r13 + 1]
    test r13, r13
    jnz .part
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; gone_slot(размер, mtime) → место в gone: там номер или NIL
gone_slot:
    mov rcx, rdi
    xor rcx, rsi
    mov rax, 0x9E3779B97F4A7C15
    imul rcx, rax
    shr rcx, 32
.next:
    mov rax, [gone_slots]
    dec rax
    and rax, rcx
    shl rax, 2
    add rax, [gone]
    mov edx, [rax]
    cmp edx, NIL
    je .done
    ; Сам файл мог уже измениться, но тогда open_same его не отдаст.
    entry rdx, rdx
    cmp [rdx + Entry.size], rdi
    jne .step
    cmp [rdx + Entry.mtime], rsi
    je .done
.step:
    inc rcx
    jmp .next
.done:
    ret

; gone_add(номер)
proc gone_add, rbx, r12, r13, r14
    mov r14, rdi
    mov rax, [ngone]
    add rax, rax
    cmp rax, [gone_slots]
    jb .add
    mov rbx, [gone]
    mov r12, [gone_slots]
    lea r13, [r12 * 2]
    mov eax, 256
    cmp r13, rax
    cmovb r13, rax
    mov [gone_slots], r13
    invoke reserve, &r13 * 4
    mov [gone], rax
    lea rdx, [r13 * 4]
    invoke fill, rax, 0xff, rdx
    xor r13d, r13d
.move:
    cmp r13, r12
    jae .moved
    mov eax, [rbx + r13 * 4]
    cmp eax, NIL
    je .step
    entry rcx, rax
    invoke gone_slot, [rcx + Entry.size], [rcx + Entry.mtime]
    mov ecx, [rbx + r13 * 4]
    mov [rax], ecx
.step:
    inc r13
    jmp .move
.moved:
    lea rsi, [r12 * 4]
    invoke unreserve, rbx
.add:
    entry rcx, r14
    invoke gone_slot, [rcx + Entry.size], [rcx + Entry.mtime]
    cmp dword [rax], NIL
    jne .known
    inc qword [ngone]
.known:
    mov [rax], r14d
    return
endproc

; receive(Rec, номер папки)
proc receive, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r13, rsi
    invoke fits, [rbx + Rec.path], [rbx + Rec.path_len]
    test eax, eax
    jz .done
    folder rdi, r13
    add rdi, Folder.rules
    xor ecx, ecx
    cmp byte [rbx + Rec.m + Meta.kind], K_DIR
    sete cl
    invoke gate, rdi, [rbx + Rec.path], [rbx + Rec.path_len], rcx
    cmp eax, SHUT
    je .done
    invoke intern_path, r13, [rbx + Rec.path], [rbx + Rec.path_len]
    mov r12, rax
    entry r13, r12
    xor r14d, r14d              ; r14 — удалён ли
    cmp byte [rbx + Rec.state], DEAD
    sete r14b
    jne .plan
    cmp byte [r13 + Entry.state], ABSENT
    jne .plan
    ; Удалён раньше, чем дошёл: ждать больше нечего.
    mov eax, [r13 + Entry.need]
    dec rax
    js .done
    need rdi, rax
    call finish
    return
.plan:
    invoke plan, r12, r14, &rbx + Rec.m, &rbx + Rec.ver, [rbx + Rec.target], [rbx + Rec.target_len]
    cmp eax, ADOPT
    jb .skip
    ja .take
    invoke settle_version, r12, [rbx + Rec.ver]
.done:
    return

.skip:
    ; Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
    cmp byte [r13 + Entry.state], LIVE
    jne .done
    mov eax, [rbx + Rec.ver]
    cmp eax, [r13 + Entry.ver]
    ja .again
    mov eax, [rbx + Rec.ver + 4]
    cmp eax, [r13 + Entry.ver + 4]
    jbe .done
.again:
    mov eax, [r13 + Entry.need]
    dec rax
    js .announce
    need rdi, rax
    call finish
.announce:
    invoke announce, r12
    return

.take:
    ; Эту версию уже просим, объявили её повторно.
    mov eax, [r13 + Entry.need]
    dec rax
    js .fresh
    need rdi, rax
    cmp byte [rdi + Need.st], FAILED
    je .fresh
    mov rax, [rbx + Rec.ver]
    cmp [rdi + Need.ver], rax
    je .done
.fresh:
    test r14d, r14d
    jz .old
    cmp byte [r13 + Entry.kind], K_FILE
    jne .old
    cmp qword [r13 + Entry.size], 0
    je .old
    invoke gone_add, r12
.old:
    invoke in_git, r12
    mov r15d, eax               ; r15 — внутри ли .git
    mov eax, [r13 + Entry.need]
    dec rax
    js .new
    need rdi, rax
    ; В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
    test r15d, r15d
    jnz .outdated
    cmp byte [rdi + Need.st], IDLE
    je .write
    cmp byte [rdi + Need.st], FAILED
    je .write
.outdated:
    mov byte [rdi + Need.st], DONE
    dec qword [open_needs]
.new:
    mov rax, [nneeds]
    need rdi, rax
    inc rax
    mov [nneeds], rax
    mov [r13 + Entry.need], eax
    inc qword [open_needs]
.write:
    mov r13, rdi
    invoke fill, r13, 0, Need_size
    mov [r13 + Need.id], r12d
    mov [r13 + Need.dead], r14b
    mov [r13 + Need.git], r15b
    invoke copy, &r13 + Need.m, &rbx + Rec.m, Meta_size
    mov rax, [rbx + Rec.ver]
    mov [r13 + Need.ver], rax
    mov rax, [targets + Buf.len]
    mov [r13 + Need.target], eax
    mov rdx, [rbx + Rec.target_len]
    mov [r13 + Need.target_len], edx
    mov eax, NIL
    mov [r13 + Need.src], rax
    invoke put, &targets, [rbx + Rec.target], rdx
    invoke queue, r13
    return
endproc

; ---- Список нужного ----

; can_wait(Need) → ZF: обычный файл не из .git, порядок ему не важен. Ничего не портит.
can_wait:
    cmp byte [rdi + Need.dead], 0
    jne .done
    cmp byte [rdi + Need.git], 0
    jne .done
    cmp byte [rdi + Need.m + Meta.kind], K_FILE
.done:
    ret

; queue(Need)
queue:
    call need_index
    call can_wait
    jne .in_order
    invoke put32, &late, rax
    ret
.in_order:
    cmp rax, [next_need]
    jae .done
    mov [next_need], rax
.done:
    ret

; take_last(Buf с номерами) → последний номер или меньше нуля, если пусто
take_last:
    mov rax, [rdi + Buf.len]
    sub rax, 4
    js .done
    mov [rdi + Buf.len], rax
    add rax, [rdi + Buf.p]
    mov eax, [rax]
.done:
    ret

; finish(Need)
finish:
    mov byte [rdi + Need.st], DONE
    dec qword [open_needs]
    mov eax, [rdi + Need.id]
    entry rax, rax
    mov dword [rax + Entry.need], 0
    ret

; fail(Need, ошибка)
fail:
    mov byte [rdi + Need.st], FAILED
    mov [rdi + Need.err], rsi
    ret

proc retry_failed, rbx, r12
    mov rbx, [needs]
    mov r12, [nneeds]
.next:
    dec r12
    js .done
    cmp byte [rbx + Need.st], FAILED
    jne .step
    mov byte [rbx + Need.st], IDLE
    invoke queue, rbx
.step:
    add rbx, Need_size
    jmp .next
.done:
    return
endproc

clear_needs:
    imul rsi, [nneeds], Need_size
    invoke release, [needs]
    invoke clear, &late
    invoke clear, &dels
    invoke clear, &git_dels
    invoke clear, &targets
    mov rsi, [gone_slots]
    shl rsi, 2
    invoke unreserve, [gone]
    xor eax, eax
    mov [nneeds], rax
    mov [gone], rax
    mov [ngone], rax
    mov [gone_slots], rax
    mov [open_needs], rax
    mov [next_need], rax
    ret

; landed(Need) → 0: на диске то, что нужно
proc landed, rbx
    mov rbx, rdi
    call need_target
    mov r8, rdx
    mov ecx, [rbx + Need.id]
    entry rdi, rcx
    mov esi, LIVE
    mov edx, DEAD
    cmp byte [rbx + Need.dead], 0
    cmovne esi, edx
    invoke set_entry, rdi, rsi, &rbx + Need.m, rax
    invoke settle_version, dword [rbx + Need.id], [rbx + Need.ver]
    invoke finish, rbx
    xor eax, eax
    return
endproc

; need_index(Need) → его номер. Портит ещё rcx и rdx.
need_index:
    mov rax, rdi
    sub rax, [needs]
    xor edx, edx
    mov ecx, Need_size
    div rcx
    ret

; temp_name(Need) → имя временного файла; живёт до следующего вызова
temp_name:
    call need_index
    mov ecx, [rdi + Need.id]
    text &temp_text, 48, ".mini-sync.%u.%u", rax, rcx
    lea rax, [temp_text]
    ret

; drop_file(Need): удаляет временный файл
proc drop_file, rbx, r12
    mov rbx, rdi
    invoke parent_dir, dword [rbx + Need.id], 0
    test rax, rax
    js .done
    mov r12, rax
    invoke temp_name, rbx
    sys unlinkat, r12, rax, 0
.done:
    return
endproc

; discard(адрес Temp)
proc discard, rbx
    mov rbx, rdi
    sys close, dword [rbx + Temp.fd]
    mov eax, [rbx + Temp.need]
    need rdi, rax
    call drop_file
    return
endproc

drop_temp:
    cmp dword [temp + Temp.fd], 0
    jl .done
    invoke discard, &temp
    mov dword [temp + Temp.fd], -1
.done:
    ret

drop_partial:
    mov edi, -1
    xchg edi, [partial_fd]
    test edi, edi
    js .done
    sys close
    invoke parent_dir, dword [partial_id], 0
    test rax, rax
    js .done
    sys unlinkat, rax, &partial_name, 0
.done:
    ret

; reset_needs(годится ли ещё принятое)
proc reset_needs, rbx
    test edi, edi
    jz .drop
    call commit
    cmp dword [temp + Temp.fd], 0
    jl .drop
    mov eax, [temp + Temp.need]
    need rbx, rax
    cmp byte [rbx + Need.st], ASKED
    jne .drop
    cmp qword [rbx + Need.m + Meta.size], BLOCK
    jbe .drop
    call drop_partial
    mov eax, [rbx + Need.id]
    mov [partial_id], eax
    mov eax, -1
    xchg eax, [temp + Temp.fd]
    mov [partial_fd], eax
    invoke temp_name, rbx
    invoke copy, &partial_name, rax, 48
.drop:
    xor ebx, ebx
.ready:
    cmp rbx, [nready]
    jae .temp
    invoke discard, &ready + rbx * Temp_size
    inc rbx
    jmp .ready
.temp:
    call drop_temp
    xor ebx, ebx
.need:
    cmp rbx, [nneeds]
    jae .clear
    need rax, rbx
    mov eax, [rax + Need.id]
    entry rax, rax
    mov dword [rax + Entry.need], 0
    inc rbx
    jmp .need
.clear:
    call clear_needs
    xor eax, eax
    mov [nready], rax
    mov [nasked], rax
    mov [asked_bytes], rax
    mov [ready_bytes], rax
    call drop_dir
    return
endproc

; ---- Замена файлов ----

; untouched(номер, каталог, имя) → 0 или ошибка, если это не то, что в индексе:
; тогда это несканированная правка, терять её нельзя.
proc untouched, rbx, r12, r13, r14
    local %$m, Meta_size
    local %$ours, Meta_size
    local %$target, PATH
    frame
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    entry r14, rbx
    invoke stat_at, r12, r13, &%$m
    test rax, rax
    jnz .changed
    invoke meta_of, r14, &%$ours
    invoke same_meta, &%$m, &%$ours
    jne .changed
    cmp byte [%$m + Meta.kind], K_LINK
    jne .same
    sys readlinkat, r12, r13, &%$target, PATH
    xor edx, edx
    test rax, rax
    cmovns rdx, rax
    invoke same_target, r14, &%$target, rdx
    jne .changed
.same:
    xor eax, eax
    return
.changed:
    invoke mark_dirty, rbx
    mov rax, E_CHANGED
    return
endproc

; tagged(куда, размер, имя, вставка): a/b.txt → a/b<вставка>.txt
proc tagged, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    invoke str_len, r13
    lea r15, [r13 + rax]        ; r15 — конец имени, затем точка
    invoke find_last, r13, '/', rax
    test rax, rax
    lea rdi, [rax + 1]
    cmovz rdi, r13
    mov rdx, r15
    sub rdx, rdi
    invoke find_last, rdi, '.', rdx
    test rax, rax
    cmovnz r15, rax
    mov rcx, r15
    sub rcx, r13
    text rbx, r12, "%.*s%s%s", rcx, r13, r14, r15
    return
endproc

; archive(номер, каталог, имя, метка времени) → 0 или ошибка
proc archive, rbx, r12, r13, r14
    local %$path, PATH
    local %$mid, 32
    local %$rel, PATH + 32
    local %$to, 2 * PATH
    frame
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    invoke path_of, rbx, &%$path
    text &%$mid, 32, "~%s", r14
    invoke tagged, &%$rel, PATH + 32, &%$path, &%$mid
    invoke root_of, rbx
    folder rcx, rax
    mov rcx, [rcx + Folder.name]
.slash:
    cmp byte [rcx], '/'
    jne .join
    inc rcx
    jmp .slash
.join:
    text &%$to, 2 * PATH, "%s/%s/%s", &versions_dir, rcx, &%$rel
    cmp rax, 2 * PATH
    jae .long
    sys renameat2, r12, r13, AT_FDCWD, &%$to, 0
    cmp rax, -ENOENT
    jne .done
    invoke make_parents, &%$to
    sys renameat2, r12, r13, AT_FDCWD, &%$to, 0
.done:
    return
.long:
    mov rax, -ENAMETOOLONG
    return
endproc

; retire(номер, каталог, имя, конфликт ли) → 0 или ошибка: старая версия уходит в копию-конфликт или в архив.
proc retire, rbx, r12, r13, r14, r15
    local %$now, 16
    local %$mid, 256
    local %$copy, 1024
    frame
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    entry r15, rbx
    test r14d, r14d
    jnz .keep
    cmp byte [r15 + Entry.kind], K_LINK
    jne .keep
    sys unlinkat, r12, r13, 0
    return
.keep:
    invoke clock_now, CLOCK_REALTIME
    invoke put_stamp, &%$now, rax
    test r14d, r14d
    jz .archive
    name_at rdi, r15
    invoke has, rdi, byte [r15 + Entry.name_len], ".sync-conflict-"
    test eax, eax
    jz .conflict
.archive:
    invoke archive, rbx, r12, r13, &%$now
    test rax, rax
    jz .done
.conflict:
    text &%$mid, 256, ".sync-conflict-%s-%s", &%$now, [cfg + Config.name]
    name_at rdx, r15
    invoke tagged, &%$copy, 1024, rdx, &%$mid
    sys renameat2, r12, r13, r12, &%$copy, RENAME_NOREPLACE
.done:
    return
endproc

; take_out(Need, каталог, конфликт ли) → 0 или ошибка: убирает наш файл с места, проверив уже снятый.
proc take_out, rbx, r12, r13, r14, r15
    mov ebx, [rdi + Need.id]
    mov r12, rsi
    mov r15, rdx
    call temp_name
    mov r14, rax
    entry rcx, rbx
    name_at r13, rcx
    sys renameat2, r12, r13, r12, r14, RENAME_NOREPLACE
    cmp rax, -ENOENT
    je .none
    test rax, rax
    js .done
    invoke untouched, rbx, r12, r14
    test rax, rax
    jnz .back
    invoke retire, rbx, r12, r14, r15
    test rax, rax
    jns .done
.back:
    mov rbx, rax
    sys renameat2, r12, r14, r12, r13, RENAME_NOREPLACE
    mov rax, rbx
.done:
    return
.none:
    xor eax, eax
    return
endproc

; link_file(файл без имени, каталог, имя) → 0 или ошибка
proc link_file, rbx, r12, r13
    local %$path, 32
    frame
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    sys linkat, rbx, "", r12, r13, AT_EMPTY_PATH
    cmp rax, -ENOENT
    jne .done
    ; До 6.10 ядро разрешало это только привилегированным.
    text &%$path, 32, "/proc/self/fd/%d", rbx
    sys linkat, AT_FDCWD, &%$path, r12, r13, AT_SYMLINK_FOLLOW
.done:
    return
endproc

; name_temp(Need, файл) → 0 или ошибка: даёт временному файлу имя
proc name_temp, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    invoke parent_dir, dword [rbx + Need.id], 0
    test rax, rax
    js .done
    mov r13, rax
    invoke temp_name, rbx
    mov r14, rax
    invoke link_file, r12, r13, r14
    cmp rax, -EEXIST
    jne .linked
    sys unlinkat, r13, r14, 0
    invoke link_file, r12, r13, r14
.linked:
    test rax, rax
    js .done
    mov byte [rbx + Need.nameless], 0
.done:
    return
endproc

; place(Need, файл) → 0 или ошибка: ставит готовый временный файл на место, если за это время ничего не поменялось.
; Сам файл нужен, только пока он без имени.
proc place, rbx, r12, r13, r14, r15
    local %$what
    local %$fd
    frame
    mov rbx, rdi
    mov [%$fd], rsi
    invoke parent_dir, dword [rbx + Need.id], 0
    test rax, rax
    js .done
    mov r12, rax
    invoke temp_name, rbx
    mov r14, rax
    mov eax, [rbx + Need.id]
    entry r15, rax
    name_at r13, r15
    invoke plan_need, rbx
    mov [%$what], eax
    cmp eax, SKIP
    jne .put
    invoke finish, rbx
    sys unlinkat, r12, r14, 0
.done:
    return

.put:
    cmp byte [r15 + Entry.state], LIVE
    jne .free
    cmp byte [r15 + Entry.kind], K_DIR
    je .dir
    sys renameat2, r12, r14, r12, r13, RENAME_EXCHANGE
    test rax, rax
    js .busy
    invoke untouched, dword [rbx + Need.id], r12, r14
    test rax, rax
    jnz .back
    xor ecx, ecx
    cmp dword [%$what], CONFLICT
    sete cl
    invoke retire, dword [rbx + Need.id], r12, r14, rcx
    test rax, rax
    jz .landed
.back:
    ; В tmp теперь здешний файл, а после ошибки tmp удаляют.
    mov rbx, rax
    sys renameat2, r12, r14, r12, r13, RENAME_EXCHANGE
    mov rax, rbx
    return
.busy:
    mov r12, rax
    invoke mark_dirty, dword [rbx + Need.id]
    mov rax, r12
    return

.dir:
    sys unlinkat, r12, r13, AT_REMOVEDIR
    cmp rax, -ENOENT
    je .free
    test rax, rax
    js .done
.free:
    cmp byte [rbx + Need.nameless], 0
    jne .link
    sys renameat2, r12, r14, r12, r13, RENAME_NOREPLACE
.placed:
    test rax, rax
    jz .landed
    mov r12, rax
    invoke mark_dirty, dword [r15 + Entry.parent]
    mov rax, r12
    return
.landed:
    invoke landed, rbx
    return
.link:
    invoke link_file, [%$fd], r12, r13
    jmp .placed
endproc

; place_or_drop(Need) → 0 или ошибка
proc place_or_drop, rbx, r12
    mov rbx, rdi
    call place
    test rax, rax
    jns .done
    mov r12, rax
    invoke drop_file, rbx
    mov rax, r12
.done:
    return
endproc

; put_dir(Need, конфликт ли) → 0 или ошибка
proc put_dir, rbx, r12, r13, r14
    local %$m, Meta_size
    frame
    mov rbx, rdi
    mov r14, rsi
    invoke parent_dir, dword [rbx + Need.id], 1
    test rax, rax
    js .done
    mov r12, rax
    mov eax, [rbx + Need.id]
    entry rax, rax
    name_at r13, rax
    cmp byte [rax + Entry.state], LIVE
    jne .make
    cmp byte [rax + Entry.kind], K_DIR
    je .make
    invoke take_out, rbx, r12, r14
    test rax, rax
    js .done
.make:
    sys mkdirat, r12, r13, 0o755
    test rax, rax
    jns .made
    mov r14, rax
    cmp rax, -EEXIST
    jne .failed
    invoke stat_at, r12, r13, &%$m
    test rax, rax
    jnz .failed
    cmp byte [%$m + Meta.kind], K_DIR
    jne .failed
.made:
    sys fchmodat, r12, r13, word [rbx + Need.m + Meta.mode]
    test rax, rax
    js .done
    invoke landed, rbx
.done:
    return
.failed:
    mov eax, [rbx + Need.id]
    entry rax, rax
    invoke mark_dirty, dword [rax + Entry.parent]
    mov rax, r14
    return
endproc

; put_link(Need) → 0 или ошибка
proc put_link, rbx, r12
    local %$to, PATH
    frame
    mov rbx, rdi
    invoke parent_dir, dword [rbx + Need.id], 1
    test rax, rax
    js .done
    mov r12, rax
    invoke need_target, rbx
    text &%$to, PATH, "%.*s", rdx, rax
    cmp rax, PATH
    jae .long
    invoke temp_name, rbx
    mov rdx, rax
    sys symlinkat, &%$to, r12, rdx
    test rax, rax
    js .done
    invoke place_or_drop, rbx
.done:
    return
.long:
    mov rax, -ENAMETOOLONG
    return
endproc

; restamp(Need) → 0 или ошибка: содержимое уже то же, меняются только mtime и права.
proc restamp, rbx, r12, r13
    mov rbx, rdi
    invoke parent_dir, dword [rbx + Need.id], 0
    test rax, rax
    js .done
    mov r12, rax
    mov eax, [rbx + Need.id]
    entry rcx, rax
    mov rdx, [rcx + Entry.ino]
    mov [rbx + Need.m + Meta.ino], rdx
    name_at r13, rcx
    invoke untouched, rax, r12, r13
    test rax, rax
    jnz .done
    sys fchmodat, r12, r13, word [rbx + Need.m + Meta.mode]
    test rax, rax
    jnz .done
    invoke set_mtime, r12, r13, [rbx + Need.m + Meta.mtime]
    test rax, rax
    jnz .done
    invoke landed, rbx
.done:
    return
endproc

; open_entry(номер) → файл или ошибка
proc open_entry, rbx
    mov rbx, rdi
    invoke parent_dir, rbx, 0
    test rax, rax
    js .done
    entry rcx, rbx
    name_at rsi, rcx
    sys openat, rax, rsi, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0
.done:
    return
endproc

; open_same(номер) → файл, если он всё ещё тот, что в индексе, или ошибка
proc open_same, rbx, r12, r13
    local %$m, Meta_size
    local %$ours, Meta_size
    frame
    mov rbx, rdi
    call open_entry
    test rax, rax
    js .done
    mov r13, rax
    entry r12, rbx
    cmp byte [r12 + Entry.state], LIVE
    jne .changed
    invoke stat_fd, r13, &%$m
    test rax, rax
    jnz .changed
    invoke meta_of, r12, &%$ours
    invoke same_meta, &%$m, &%$ours
    jne .changed
    mov rax, r13
.done:
    return
.changed:
    sys close, r13
    invoke mark_dirty, rbx
    mov rax, E_CHANGED
    return
endproc

; ---- Запрос содержимого ----

; hash_blocks(файл, размер, Buf) → удалось ли: дописывает хеши блоков; при ошибке Buf остаётся как был.
proc hash_blocks, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, [r13 + Buf.len]
    xor r15d, r15d
.next:
    cmp r15, r12
    jae .yes
    invoke pread_all, rbx, &scratch, BLOCK, r15
    test rax, rax
    js .no
    mov rsi, rax
    invoke xxh64, &scratch, rsi, 0
    invoke put64, r13, rax
    add r15, BLOCK
    jmp .next
.yes:
    mov eax, 1
    return
.no:
    mov [r13 + Buf.len], r14
    xor eax, eax
    return
endproc

; ask(Need)
proc ask, rbx, r12, r13, r14, r15
    local %$path, PATH
    frame
    mov rbx, rdi
    mov r12d, [rbx + Need.id]
    entry rcx, r12
    mov r13, r12                ; r13 — откуда взять совпавшие блоки
    cmp byte [rcx + Entry.state], LIVE
    jne .gone
    cmp byte [rcx + Entry.kind], K_FILE
    je .request
.gone:
    mov r13d, NIL
    cmp qword [gone_slots], 0
    je .request
    invoke gone_slot, [rbx + Need.m + Meta.size], [rbx + Need.m + Meta.mtime]
    mov r13d, [rax]
.request:
    invoke open_frame, REQUEST
    mov r15, rax
    invoke need_index, rbx
    invoke put32, &outb, rax
    invoke root_of, r12
    invoke put16, &outb, rax
    invoke put64, &outb, [rbx + Need.ver]
    invoke path_of, r12, &%$path
    invoke put_text, &outb, &%$path, rax
    mov eax, NIL
    mov [rbx + Need.src], rax

    mov byte [rbx + Need.resume], 0
    mov edi, [partial_fd]
    test edi, edi
    js .source
    cmp [partial_id], r12d
    jne .source
    invoke hash_blocks, rdi, [rbx + Need.m + Meta.size], &outb
    mov [rbx + Need.resume], al
    test eax, eax
    jnz .end
.source:
    cmp r13d, NIL
    je .end
    entry r14, r13
    mov rax, [r14 + Entry.size]
    mov rcx, [rbx + Need.m + Meta.size]
    cmp rax, rcx
    je .hash
    cmp rax, BLOCK
    jbe .end
    cmp rcx, BLOCK
    jbe .end
.hash:
    invoke open_same, r13
    test rax, rax
    js .end
    mov r12, rax
    invoke hash_blocks, r12, [r14 + Entry.size], &outb
    push rax
    sys close, r12
    pop rax
    test eax, eax
    jz .end
    mov [rbx + Need.src], r13
    invoke meta_of, r14, &rbx + Need.src_m
.end:
    invoke end_frame, r15
    mov byte [rbx + Need.st], ASKED
    invoke need_index, rbx
    mov rcx, [nasked]
    mov [asked + rcx * 4], eax
    inc qword [nasked]
    mov rax, [rbx + Need.m + Meta.size]
    add [asked_bytes], rax
    return
endproc

; start_need(Need) → 0 или ошибка
proc start_need, rbx
    mov rbx, rdi
    invoke need_folder, rbx
    cmp byte [rax + Folder.stopped], 0
    jne .stopped
    invoke plan_need, rbx
    cmp eax, SKIP
    je .skip
    cmp byte [rbx + Need.m + Meta.kind], K_DIR
    je .dir
    cmp byte [rbx + Need.m + Meta.kind], K_LINK
    je .link
    mov ecx, [rbx + Need.id]
    entry rcx, rcx
    cmp byte [rcx + Entry.state], LIVE
    jne .ask
    cmp byte [rcx + Entry.kind], K_FILE
    jne .ask
    mov rax, [rbx + Need.m + Meta.size]
    cmp rax, [rcx + Entry.size]
    jne .ask
    mov rax, [rbx + Need.m + Meta.mtime]
    cmp rax, [rcx + Entry.mtime]
    jne .ask
    test word [rbx + Need.m + Meta.mode], SWAPPED
    jnz .ask
    mov ecx, SECOND
    call floor_div
    test rdx, rdx
    jz .ask
    invoke restamp, rbx
    return
.ask:
    invoke ask, rbx
    xor eax, eax
    return
.dir:
    xor esi, esi
    cmp eax, CONFLICT
    sete sil
    invoke put_dir, rbx
    return
.link:
    invoke put_link, rbx
    return
.skip:
    invoke finish, rbx
    xor eax, eax
    return
.stopped:
    mov rax, E_STOPPED
    return
endproc

; need_folder(Need) → Folder, в которой он лежит
need_folder:
    mov edi, [rdi + Need.id]
    call root_of
    folder rax, rax
    ret

; ---- Приём содержимого ----

; fill_temp(временный файл, Need) → 0 или ошибка: начинает с копии старого
proc fill_temp, rbx, r12, r13, r14
    local %$m, Meta_size
    frame
    mov r12, rdi
    mov rbx, rsi
    invoke open_same, [rbx + Need.src]
    test rax, rax
    js .done
    mov r13, rax
    mov rdx, [rbx + Need.src_m + Meta.size]
    cmp rdx, [rbx + Need.m + Meta.size]
    cmova rdx, [rbx + Need.m + Meta.size]
    invoke copy_data, r13, r12, rdx
    mov r14, rax
    test rax, rax
    jnz .close
    invoke stat_fd, r13, &%$m
    test rax, rax
    jnz .changed
    invoke same_meta, &%$m, &rbx + Need.src_m
    je .close
.changed:
    invoke mark_dirty, [rbx + Need.src]
    mov r14, E_CHANGED
.close:
    sys close, r13
    mov rax, r14
    test rax, rax
    jnz .done
    sys ftruncate, r12, [rbx + Need.m + Meta.size]
.done:
    return
endproc

; make_temp(Need) → 0 или ошибка: временный файл в temp
proc make_temp, rbx, r12, r13, r14
    mov rbx, rdi
    invoke parent_dir, dword [rbx + Need.id], 1
    test rax, rax
    js .done
    mov r12, rax
    invoke need_index, rbx
    mov r14, rax
    mov byte [rbx + Need.nameless], 0
    cmp byte [rbx + Need.resume], 0
    jne .named
    cmp dword [rbx + Need.src], NIL
    jne .named
    ; Большому имя нужно, чтобы продолжить после обрыва, а замене — чтобы обменяться со старым.
    cmp qword [rbx + Need.m + Meta.size], BLOCK
    ja .named
    mov ecx, [rbx + Need.id]
    entry rcx, rcx
    cmp byte [rcx + Entry.state], LIVE
    je .named
    movzx r10d, word [rbx + Need.m + Meta.mode]
    and r10d, 0o777
    sys openat, r12, ".", O_RDWR | O_TMPFILE | O_CLOEXEC, r10
    test rax, rax
    js .named                   ; умеет не всякая ФС
    mov byte [rbx + Need.nameless], 1
    jmp .opened
.named:
    invoke temp_name, rbx
    mov r13, rax
    cmp byte [rbx + Need.resume], 0
    je .create

    mov byte [rbx + Need.resume], 0
    mov eax, -1
    xchg eax, [partial_fd]
    test eax, eax
    js .lost
    mov [temp + Temp.need], r14d
    mov [temp + Temp.fd], eax
    sys renameat2, r12, &partial_name, r12, r13, 0
    test rax, rax
    js .done
    sys ftruncate, dword [temp + Temp.fd], [rbx + Need.m + Meta.size]
.done:
    return
.lost:
    mov rax, E_CHANGED
    return

.create:
    call .open
    cmp rax, -EEXIST
    jne .opened
    sys unlinkat, r12, r13, 0
    call .open
.opened:
    test rax, rax
    js .done
    mov [temp + Temp.need], r14d
    mov [temp + Temp.fd], eax
    ; Без старой копии содержимое придёт целиком.
    cmp dword [rbx + Need.src], NIL
    je .empty
    invoke fill_temp, rax, rbx
    return
.empty:
    xor eax, eax
    return
.open:
    ; Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
    movzx r10d, word [rbx + Need.m + Meta.mode]
    and r10d, 0o777
    sys openat, r12, r13, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, r10
    ret
endproc

; asked_place(номер в needs) → его место в asked или -1. Портит ещё только rcx.
asked_place:
    xor eax, eax
    mov rcx, [nasked]
.next:
    cmp rax, rcx
    jae .none
    cmp [asked + rax * 4], edi
    je .done
    inc rax
    jmp .next
.none:
    mov rax, -1
.done:
    ret

; on_data(номер в needs, место в файле, байты, сколько)
proc on_data, rbx, r12, r13, r14
    need rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    cmp byte [rbx + Need.st], ASKED
    jne .done
    cmp dword [temp + Temp.fd], 0
    jge .write
    invoke make_temp, rbx
    test rax, rax
    jnz .failed
.write:
    invoke pwrite_all, dword [temp + Temp.fd], r13, r14, r12
    test rax, rax
    jz .done
.failed:
    mov [rbx + Need.err], rax
    mov byte [rbx + Need.st], BROKEN
    call drop_temp
.done:
    return
endproc

; arrived(Need) → 0 или ошибка: содержимое в temp полное
proc arrived, rbx
    local %$m, Meta_size
    frame
    mov rbx, rdi
    invoke stat_fd, dword [temp + Temp.fd], &%$m
    test rax, rax
    jnz .done
    mov rcx, [%$m + Meta.size]
    cmp rcx, [rbx + Need.m + Meta.size]
    jne .short
    mov si, [rbx + Need.m + Meta.mode]
    and esi, 0o777
    cmp si, [%$m + Meta.mode]
    je .stamp
    sys fchmod, dword [temp + Temp.fd], rsi
    test rax, rax
    jnz .done
.stamp:
    invoke set_mtime, dword [temp + Temp.fd], 0, [rbx + Need.m + Meta.mtime]
    test rax, rax
    jnz .done
    mov rax, [%$m + Meta.ino]
    mov [rbx + Need.m + Meta.ino], rax
    mov rax, [rbx + Need.m + Meta.size]
    add [ready_bytes], rax
    cmp rax, BLOCK
    jbe .ready
    ; Большому запись начинаем сразу, пока идут остальные.
    sys sync_file_range, dword [temp + Temp.fd], 0, 0, SYNC_FILE_RANGE_WRITE
.ready:
    mov byte [rbx + Need.st], READY
    cmp qword [nready], 0
    jne .add
    call mono_ms
    mov [ready_at], rax
.add:
    mov rcx, [nready]
    mov rax, [temp]
    mov [ready + rcx * Temp_size], rax
    inc qword [nready]
    mov dword [temp + Temp.fd], -1
    xor eax, eax
.done:
    return
.short:
    mov rax, E_PEER
    return
endproc

; end_file(Need, цел ли файл у пира) → 0 или ошибка
proc end_file, rbx
    local %$m, Meta_size
    frame
    mov rbx, rdi
    test esi, esi
    jz .broken
    cmp dword [temp + Temp.fd], 0
    jge .arrived
    ; Ничего не пришло: совпали все блоки.
    mov eax, [rbx + Need.id]
    cmp [rbx + Need.src], rax
    jne .copy
    entry rdi, rax
    invoke meta_of, rdi, &%$m
    invoke same_meta, &%$m, &rbx + Need.src_m
    jne .copy
    mov rax, [rbx + Need.src_m + Meta.size]
    cmp rax, [rbx + Need.m + Meta.size]
    jne .copy
    invoke restamp, rbx
    return
.copy:
    invoke make_temp, rbx
    test rax, rax
    jnz .done
.arrived:
    invoke arrived, rbx
.done:
    return
.broken:
    mov rax, E_PEER
    return
endproc

; on_end(номер в needs, цел ли файл у пира)
proc on_end, rbx
    need rbx, rdi
    call asked_place
    dec qword [nasked]
    mov rcx, [nasked]
    mov ecx, [asked + rcx * 4]
    mov [asked + rax * 4], ecx
    mov rax, [rbx + Need.m + Meta.size]
    sub [asked_bytes], rax
    cmp byte [rbx + Need.st], BROKEN
    je .broken
    cmp byte [rbx + Need.st], ASKED
    jne .done
    invoke end_file, rbx, rsi
    test rax, rax
    jz .done
    invoke fail, rbx, rax
    jmp .done
.broken:
    mov byte [rbx + Need.st], FAILED
.done:
    call drop_temp
    return
endproc

; holds(номер, байты, сколько) → то же ли в нашем файле
proc holds, rbx, r12, r13
    mov r12, rsi
    mov r13, rdx
    call open_same
    test rax, rax
    js .no
    mov rbx, rax
    invoke pread_all, rbx, &scratch, r13, 0
    push rax
    sys close, rbx
    pop rax
    cmp rax, r13
    jne .no
    invoke same_bytes, &scratch, r12, r13
    jne .no
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; on_content(номер, версии, байты, сколько): содержимое, пришедшее без запроса. Что не подошло, запросит pull.
proc on_content, rbx, r12, r13, r14, r15
    mov r12, rdi
    entry r15, r12
    mov eax, [r15 + Entry.need]
    dec rax
    js .done
    need rbx, rax
    mov r13, rdx
    mov r14, rcx
    cmp byte [rbx + Need.st], IDLE
    jne .done
    cmp byte [rbx + Need.dead], 0
    jne .done
    cmp [rbx + Need.ver], rsi
    jne .done
    cmp byte [rbx + Need.m + Meta.kind], K_FILE
    jne .done
    cmp [rbx + Need.m + Meta.size], r14
    jne .done
    cmp r14, BLOCK
    ja .done
    cmp qword [nready], BATCH
    jae .done
    invoke need_folder, rbx
    cmp byte [rax + Folder.stopped], 0
    jne .done
    cmp byte [r15 + Entry.state], LIVE
    jne .write
    cmp byte [r15 + Entry.kind], K_FILE
    jne .write
    cmp [r15 + Entry.size], r14
    jne .write
    mov rax, [rbx + Need.m + Meta.mtime]
    cmp rax, [r15 + Entry.mtime]
    jne .compare
    test word [rbx + Need.m + Meta.mode], SWAPPED
    jz .done
.compare:
    invoke holds, r12, r13, r14
    test eax, eax
    jz .write
    invoke restamp, rbx
    return

.write:
    push qword [temp]           ; большой файл мог ещё не кончиться
    mov dword [temp + Temp.fd], -1
    mov eax, NIL
    mov [rbx + Need.src], rax
    invoke make_temp, rbx
    test rax, rax
    jnz .drop
    invoke pwrite_all, dword [temp + Temp.fd], r13, r14, 0
    test rax, rax
    jnz .drop
    invoke arrived, rbx
    test rax, rax
    jnz .drop
    mov byte [pushed], 1
.drop:
    call drop_temp
    pop qword [temp]
.done:
    return
endproc

; ---- Запись пачками ----

; used(номер) → обещано ли его содержимое запросу, который ещё ждёт ответа
used:
    xor edx, edx
.next:
    cmp rdx, [nasked]
    jae .no
    mov ecx, [asked + rdx * 4]
    inc rdx
    need rcx, rcx
    cmp byte [rcx + Need.st], ASKED
    jne .next
    cmp [rcx + Need.src], rdi
    jne .next
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; write_out(сколько в ready): иначе fsync ждал бы каждый файл отдельно.
proc write_out, rbx, r12
    mov r12, rdi
    xor ebx, ebx
.next:
    sys sync_file_range, dword [ready + rbx * Temp_size + Temp.fd], 0, 0, SYNC_FILE_RANGE_WRITE
    inc rbx
    cmp rbx, r12
    jb .next
    return
endproc

; sync_together(сколько в ready) → 1 — fsync всех кончились, итоги в synced; 0 — ядро io_uring не даёт
proc sync_together, rbx, r12, r13, r14, r15
    local %$params, RingParams_size
    local %$calls
    frame
    mov rbx, rdi
    invoke fill, &%$params, 0, RingParams_size
    sys io_uring_setup, rbx, &%$params
    test rax, rax
    js .refused
    mov r12, rax                ; r12 — кольцо
    test dword [%$params + RingParams.features], RING_SINGLE_MMAP
    jz .unmapped
    mov eax, [%$params + RingParams.cq_entries]
    imul eax, eax, RingDone_size
    add eax, [%$params + RingParams.cq_cqes]
    mov ecx, [%$params + RingParams.sq_entries]
    shl ecx, 2
    add ecx, [%$params + RingParams.sq_array]
    cmp eax, ecx
    cmovb eax, ecx
    mov r13, rax                ; r13 — сколько занимают очереди
    sys mmap, 0, r13, PROT_READ | PROT_WRITE, MAP_SHARED, r12, 0
    test rax, rax
    js .unmapped
    mov r14, rax                ; r14 — очереди
    mov esi, [%$params + RingParams.sq_entries]
    imul esi, esi, RingCall_size
    sys mmap, 0, rsi, PROT_READ | PROT_WRITE, MAP_SHARED, r12, RING_CALLS
    test rax, rax
    js .no_calls
    mov [%$calls], rax

    invoke write_out, rbx
    mov rdi, [%$calls]
    mov edx, [%$params + RingParams.sq_array]
    add rdx, r14
    xor ecx, ecx
.call:
    mov byte [rdi + RingCall.op], RING_FSYNC
    mov eax, [ready + rcx * Temp_size + Temp.fd]
    mov [rdi + RingCall.fd], eax
    mov [rdi + RingCall.user], rcx
    mov [rdx + rcx * 4], ecx
    add rdi, RingCall_size
    inc rcx
    cmp rcx, rbx
    jb .call
    mov eax, [%$params + RingParams.sq_tail]
    mov [r14 + rax], ebx

    mov r15, rbx                ; r15 — сколько ещё не отдано ядру
.wait:
    sys io_uring_enter, r12, r15, rbx, RING_WAIT, 0, 0
    cmp rax, -EINTR
    je .wait
    test rax, rax
    js .stop
    sub r15, rax
    mov eax, [%$params + RingParams.cq_tail]
    cmp [r14 + rax], ebx
    jb .wait

    mov edx, [%$params + RingParams.cq_cqes]
    add rdx, r14
    mov rcx, rbx
.result:
    mov rsi, [rdx + RingDone.user]
    movsxd rax, dword [rdx + RingDone.res]
    mov [synced + rsi * 8], rax
    add rdx, RingDone_size
    dec rcx
    jnz .result
    jmp .unmap                  ; дальше rbx — ответ, здесь он не 0
.stop:
    xor ebx, ebx
.unmap:
    mov esi, [%$params + RingParams.sq_entries]
    imul esi, esi, RingCall_size
    sys munmap, [%$calls], rsi
.unmap_rings:
    sys munmap, r14, r13
.close:
    sys close, r12
    xor eax, eax
    test ebx, ebx
    setnz al
    return
.no_calls:
    xor ebx, ebx
    jmp .unmap_rings
.unmapped:
    xor ebx, ebx
    jmp .close
.refused:
    xor eax, eax
    return
endproc

; Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
proc commit, rbx, r12, r13, r14, r15
    cmp qword [nready], 0
    je .done
    mov byte [pushed], 0
    mov r12, [next_need]        ; r12 — первое в needs, чего ещё ждёт .git
    xor ecx, ecx
.asked:
    cmp rcx, [nasked]
    jae .sort
    mov eax, [asked + rcx * 4]
    inc rcx
    cmp rax, r12
    jae .asked
    need rdx, rax
    cmp byte [rdx + Need.git], 0
    je .asked
    cmp byte [rdx + Need.st], DONE
    je .asked
    mov r12, rax
    jmp .asked

.sort:
    xor ebx, ebx
    xor r13d, r13d              ; r13 — сколько ставим
    xor r14d, r14d              ; r14 — сколько ждёт дальше
    mov qword [ready_bytes], 0
    mov byte [git_too], 0
.ready:
    cmp rbx, [nready]
    jae .sync
    mov eax, [ready + rbx * Temp_size + Temp.need]
    need r15, rax
    invoke used, dword [r15 + Need.id]
    test eax, eax
    jnz .later
    mov eax, [ready + rbx * Temp_size + Temp.need]
    cmp rax, r12
    jb .now
    cmp byte [r15 + Need.git], 0
    jne .later
.now:
    mov al, [r15 + Need.git]
    or [git_too], al
    mov rax, [ready + rbx * Temp_size]
    mov [ready + r13 * Temp_size], rax
    inc r13
    jmp .sorted
.later:
    mov rax, [ready + rbx * Temp_size]
    mov [rest + r14 * Temp_size], rax
    inc r14
    mov rax, [r15 + Need.m + Meta.size]
    add [ready_bytes], rax
.sorted:
    inc rbx
    jmp .ready

    ; Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
.sync:
    call mono_ms
    mov [ready_at], rax
    lea rdx, [r13 * 8]
    invoke fill, &synced, 0, rdx
    ; После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
    cmp byte [git_too], 0
    jne .whole
    cmp r13, TOGETHER_MOST
    jae .whole
    cmp r13, TOGETHER_FROM
    jb .each
    invoke sync_together, r13
    test eax, eax
    jnz .place
    cmp r13, SYNCFS_FROM
    jb .each
.whole:
    sys syncfs, dword [ready + Temp.fd]
    test rax, rax
    jz .place
.each:
    cmp r13, 1
    jbe .one
    invoke write_out, r13
.one:
    xor ebx, ebx
.fsync:
    cmp rbx, r13
    jae .place
    sys fsync, dword [ready + rbx * Temp_size + Temp.fd]
    mov [synced + rbx * 8], rax
    inc rbx
    jmp .fsync

.place:
    xor ebx, ebx
.next:
    cmp rbx, r13
    jae .rest
    mov eax, [ready + rbx * Temp_size + Temp.need]
    need r15, rax
    mov r12, [synced + rbx * 8]
    cmp byte [r15 + Need.st], READY
    jne .discard
    test r12, r12
    js .discard
    cmp byte [r15 + Need.nameless], 0
    je .close
    mov ecx, [r15 + Need.id]
    entry rcx, rcx
    cmp byte [rcx + Entry.state], LIVE
    je .name
    invoke place, r15, dword [ready + rbx * Temp_size + Temp.fd]
    mov r12, rax
    sys close, dword [ready + rbx * Temp_size + Temp.fd]
    mov rax, r12
    jmp .placed
.name:
    invoke name_temp, r15, dword [ready + rbx * Temp_size + Temp.fd]
    mov r12, rax
    test rax, rax
    js .discard
.close:
    sys close, dword [ready + rbx * Temp_size + Temp.fd]
    invoke place_or_drop, r15
.placed:
    test rax, rax
    jns .step
    invoke fail, r15, rax
    jmp .step
.discard:
    invoke discard, &ready + rbx * Temp_size
    cmp byte [r15 + Need.st], READY
    jne .step
    invoke fail, r15, r12
.step:
    inc rbx
    jmp .next
.rest:
    lea rdx, [r14 * Temp_size]
    invoke copy, &ready, &rest, rdx
    mov [nready], r14
.done:
    return
endproc

; delete_need(Need) → 0 или ошибка
proc delete_need, rbx, r12, r13
    mov rbx, rdi
    call need_folder
    cmp byte [rax + Folder.stopped], 0
    jne .stopped
    invoke plan_need, rbx
    cmp eax, SKIP
    je .finish
    mov eax, [rbx + Need.id]
    entry r12, rax
    cmp byte [r12 + Entry.state], LIVE
    jne .landed
    invoke parent_dir, rax, 0
    cmp rax, -ENOENT
    je .landed
    test rax, rax
    js .done
    mov r13, rax
    cmp byte [r12 + Entry.kind], K_DIR
    je .dir
    invoke take_out, rbx, r13, 0
    test rax, rax
    js .done
.landed:
    invoke landed, rbx
.done:
    return

.dir:
    xor r8d, r8d                ; есть ли внутри то, что ещё ждёт удаления
    mov eax, [rbx + Need.id]
    each_child rax, rcx
        entry rdx, rcx
        cmp byte [rdx + Entry.state], LIVE
        jne .next
        cmp dword [rdx + Entry.need], 0
        je .ours
        inc r8d
.next:
    next_child rcx
    test r8d, r8d
    jnz .wait
    name_at rsi, r12
    sys unlinkat, r13, rsi, AT_REMOVEDIR
    cmp rax, -ENOTEMPTY
    je .landed
    cmp rax, -ENOENT
    je .landed
    test rax, rax
    js .done
    jmp .landed
.ours:
    ; Внутри появилось наше: каталог остаётся и возвращается пиру.
    mov eax, [rbx + Need.ver]
    cmp eax, [r12 + Entry.ver]
    cmovb eax, [r12 + Entry.ver]
    mov [r12 + Entry.ver], eax
    mov eax, [rbx + Need.ver + 4]
    cmp eax, [r12 + Entry.ver + 4]
    cmovb eax, [r12 + Entry.ver + 4]
    mov [r12 + Entry.ver + 4], eax
    invoke bump, dword [rbx + Need.id]
.finish:
    invoke finish, rbx
    xor eax, eax
    return
.wait:
    mov rax, E_WAIT
    return
.stopped:
    mov rax, E_STOPPED
    return
endproc

; delete_all(Buf с номерами)
proc delete_all, rbx, r12
    mov r12, rdi
    ; Дети идут после родителей, удалять надо наоборот.
.next:
    invoke take_last, r12
    test rax, rax
    js .done
    need rbx, rax
    cmp byte [rbx + Need.st], IDLE
    jne .next
    invoke delete_need, rbx
    test rax, rax
    jns .next
    invoke fail, rbx, rax
    jmp .next
.done:
    return
endproc

; git_waits → ждёт ли что-нибудь из .git ответа или записи
git_waits:
    xor ecx, ecx
.asked:
    cmp rcx, [nasked]
    jae .all_asked
    mov eax, [asked + rcx * 4]
    inc rcx
    need rax, rax
    cmp byte [rax + Need.git], 0
    je .asked
    jmp .yes
.all_asked:
    xor ecx, ecx
.ready:
    cmp rcx, [nready]
    jae .no
    mov eax, [ready + rcx * Temp_size + Temp.need]
    inc rcx
    need rax, rax
    cmp byte [rax + Need.git], 0
    je .ready
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

rest_pull:
    cmp qword [nneeds], 0
    jne .done
    invoke give_back, [needs]
    invoke give_back, [late + Buf.p]
    invoke give_back, [dels + Buf.p]
    invoke give_back, [git_dels + Buf.p]
    invoke give_back, [targets + Buf.p]
.done:
    ret

; pull_all → 1, когда не осталось ничего; доводит принятое до диска
proc pull_all, rbx
.next:
    mov rcx, [batch]
    cmp [nasked], rcx
    jae .started
    mov rax, [next_need]
    cmp rax, [nneeds]
    jae .late
    cmp qword [asked_bytes], AHEAD
    jae .started
    inc qword [next_need]
    need rbx, rax
    invoke can_wait, rbx
    je .next
    jmp .take
.late:
    cmp qword [asked_bytes], AHEAD_LATE
    jae .started
    invoke take_last, &late
    test rax, rax
    js .started
    need rbx, rax
.take:
    cmp byte [rbx + Need.st], IDLE
    jne .next
    cmp byte [rbx + Need.dead], 0
    je .start
    lea rdi, [dels]
    lea rcx, [git_dels]
    cmp byte [rbx + Need.git], 0
    cmovne rdi, rcx
    invoke put32, rdi, rax
    jmp .next
.start:
    invoke start_need, rbx
    test rax, rax
    jns .next
    invoke fail, rbx, rax
    jmp .next

.started:
    cmp qword [nasked], 0
    je .commit
    cmp byte [pushed], 0
    jne .commit
    mov rcx, [batch]
    cmp [nready], rcx
    jae .commit
    cmp qword [ready_bytes], 64 << 20
    ja .commit
    cmp qword [nready], 0
    je .waiting
    call mono_ms
    sub rax, [ready_at]
    cmp rax, COMMIT_EVERY
    jl .waiting
.commit:
    call commit
.waiting:
    ; Удалять — только когда с удаляемых всё скопировано.
    mov rax, [next_need]
    cmp rax, [nneeds]
    jb .no
    cmp qword [git_dels + Buf.len], 0
    je .others
    call git_waits
    test eax, eax
    jnz .others
    invoke delete_all, &git_dels
.others:
    cmp qword [nasked], 0
    jne .no
    cmp qword [late + Buf.len], 0
    jne .no
    call drop_partial
    invoke delete_all, &dels
    xor eax, eax
    cmp qword [open_needs], 0
    sete al
    return
.no:
    xor eax, eax
    return
endproc

pull:
    cmp byte [peer + Peer.has_synced], 0
    je .done
    call pull_all
    test eax, eax
    jz .rest
    cmp qword [nneeds], 0
    je .seen
    call clear_needs
.seen:
    invoke set_seen, [peer + Peer.epoch], [peer + Peer.synced]
.rest:
    call drop_dir
    jmp save
.done:
    ret
