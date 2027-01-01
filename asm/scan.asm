; Локальные изменения: события inotify и сверка каталогов с индексом.

struc Sub
    .id resd 1
    .gate resd 1
endstruc

section .data
first_event: dq -1
dir_fd: dq -1                   ; каталог, открытый последним в parent_dir
dir_id: dd NIL
starting: db 1

section .bss
alignb 8
cfg: resb Config_size
folders: resq 1
nfolders: resq 1
me: resq 1                      ; какая из двух версий в ver — наша
events: resq 1                  ; дескриптор inotify
watch_err: resq 1
wds: resq 1                     ; номера записей по номерам наблюдений
nwds: resq 1
dirty: resq 1
spare: resq 1                   ; пока разбирается один список, новое копится в другом
ndirty: resq 1
quick: resq 1                   ; файлы, дописанные до конца: уходят без паузы
nquick: resq 1
last_event: resq 1
changed: resq 1                 ; что объявить пиру, по порядку
changed_head: resq 1
nchanged: resq 1
subs: resq 1                    ; подкаталоги; у каждого уровня рекурсии свой хвост
nsubs: resq 1
scan_path: resb PATH
folder_ok: resb 1 << 16
rescan: resb 1
greeted: resb 1

section .text

init_scan:
%macro reserve_for 2
    invoke reserve, %2
    mov [%1], rax
%endmacro
    reserve_for wds, 1 << 32
    reserve_for dirty, 1 << 32
    reserve_for spare, 1 << 32
    reserve_for quick, 1 << 32
    reserve_for changed, 1 << 34
    reserve_for subs, 1 << 32
    ret

; each_child номер, регистр: перебирает прямых потомков, номер — в регистре; тело — до next_child.
%macro each_child 2
    %push children
    entry %2, %1
    mov half_%2, [%2 + Entry.child]
%$next:
    cmp half_%2, NIL
    je %$end
%endmacro
%macro next_child 1
    entry %1, %1
    mov half_%1, [%1 + Entry.next]
    jmp %$next
%$end:
    %pop children
%endmacro

; starts(байты, длина, строка): начинаются ли с неё. Портит только rax и rcx.
starts:
    xor ecx, ecx
.next:
    mov al, [rdx + rcx]
    test al, al
    jz .done
    cmp rcx, rsi
    je .short
    cmp al, [rdi + rcx]
    jne .done
    inc rcx
    jmp .next
.short:
    test rdi, rdi
.done:
    ret

; is_temp(имя, длина) → временное ли; rdi и rsi остаются прежними
is_temp:
    invoke starts, rdi, rsi, ".mini-sync."
    je .yes
    cmp rsi, 4
    jbe .no
    cmp dword [rdi + rsi - 4], '.tmp'
    jne .no
    invoke starts, rdi, rsi, ".syncthing."
    je .yes
    invoke starts, rdi, rsi, "~syncthing~"
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; stop_folder(Folder, причина)
stop_folder:
    mov byte [rdi + Folder.stopped], 1
    mov rdx, rsi
    text &rdi + Folder.err, 512, "%s", rdx
    ret

; announce(номер): новая версия, её узнает пир
announce:
    entry rcx, rdi
    mov rax, [last_seq]
    inc rax
    mov [last_seq], rax
    mov [rcx + Entry.seq], rax
    cmp byte [greeted], 0
    je .log
    mov rax, [changed]
    mov rcx, [nchanged]
    mov edi, edi
    mov [rax + rcx * 8], rdi
    inc qword [nchanged]
.log:
    jmp log_entry

; bump(номер)
proc bump, rbx
    mov rbx, rdi
    ; Нужны только секунды, а грубые часы втрое дешевле.
    invoke clock_now, CLOCK_REALTIME_COARSE
    entry rcx, rbx
    mov rdx, [me]
    lea rcx, [rcx + Entry.ver + rdx * 4]
    mov edx, [rcx]
    inc edx
    cmp eax, edx
    cmovb eax, edx
    mov [rcx], eax
    invoke announce, rbx
    return
endproc

WATCHED equ IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_MOVE_SELF | IN_EXCL_UNLINK | IN_ONLYDIR

; watch(номер, каталог)
proc watch, rbx
    local %$self, 32
    frame
    mov rbx, rdi
    mov rcx, rsi
    ; Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
    text &%$self, 32, "/proc/self/fd/%u", rcx
    sys inotify_add_watch, [events], &%$self, WATCHED
    test rax, rax
    js .failed
    mov rdx, [wds]
.grow:
    mov rcx, [nwds]
    cmp rcx, rax
    ja .known
    mov dword [rdx + rcx * 4], NIL
    inc qword [nwds]
    jmp .grow
.known:
    mov ecx, [rdx + rax * 4]
    cmp ecx, NIL
    je .free
    cmp ecx, ebx
    je .free
    entry rcx, rcx
    mov dword [rcx + Entry.wd], -1
.free:
    mov [rdx + rax * 4], ebx
    entry rcx, rbx
    mov [rcx + Entry.wd], eax
    return
.failed:
    mov [watch_err], rax
    return
endproc

; unwatch(номер): снимает наблюдение со всего поддерева — уехавший каталог сохраняет старые wd.
proc unwatch, rbx, r12
    mov rbx, rdi
    entry rcx, rbx
    mov esi, -1
    xchg esi, [rcx + Entry.wd]
    test esi, esi
    js .children
    mov rax, [wds]
    cmp [rax + rsi * 4], ebx
    jne .children
    mov dword [rax + rsi * 4], NIL
    sys inotify_rm_watch, [events], rsi
.children:
    each_child rbx, r12
        entry rcx, r12
        cmp byte [rcx + Entry.kind], K_DIR
        jne .next
        invoke unwatch, r12
.next:
    next_child r12
    return
endproc

; bury(номер): удалён здесь вместе со всем, что в нём
proc bury, rbx, r12
    mov r12, rdi
    entry rbx, r12
    cmp byte [rbx + Entry.state], LIVE
    jne .dead
    mov byte [rbx + Entry.state], DEAD
    mov qword [rbx + Entry.size], 0
    call now_ns
    mov [rbx + Entry.mtime], rax
    invoke bump, r12
.dead:
    cmp dword [rbx + Entry.wd], 0
    jl .children
    invoke unwatch, r12
.children:
    invoke bury_children, r12
    return
endproc
proc bury_children, rbx
    each_child rdi, rbx
        invoke bury, rbx
    next_child rbx
    return
endproc

; hide(номер): закрыт правилами
proc hide, rbx, r12
    mov rbx, rdi
    entry rcx, rbx
    cmp byte [rcx + Entry.state], LIVE
    jne .hidden
    mov byte [rcx + Entry.state], HIDDEN
    invoke log_entry, rbx
.hidden:
    invoke unwatch, rbx
    each_child rbx, r12
        invoke hide, r12
    next_child r12
    return
endproc

; revive(номер): возвращает удалённый каталог и каталоги над ним
proc revive, rbx, r12
    local %$m, Meta_size
    frame
    mov rbx, rdi
.next:
    entry r12, rbx
    cmp byte [r12 + Entry.state], DEAD
    jne .done
    invoke fill, &%$m, 0, Meta_size
    mov ax, [r12 + Entry.mode]
    mov [%$m + Meta.mode], ax
    mov byte [%$m + Meta.kind], K_DIR
    invoke set_entry, r12, LIVE, &%$m, 0, 0
    invoke bump, rbx
    mov ebx, [r12 + Entry.parent]
    jmp .next
.done:
    return
endproc

; observe(номер, Meta с диска, каталог, имя в нём)
proc observe, rbx, r12, r13, r14, r15
    local %$target, PATH
    local %$was, Meta_size
    frame
    mov r12, rdi
    mov r13, rsi
    entry rbx, r12
    cmp byte [r13 + Meta.kind], K_DIR
    jne .known
    cmp byte [rbx + Entry.kind], K_DIR
    jne .known
    cmp byte [rbx + Entry.state], DEAD
    jne .known
    ; Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
    mov ax, [r13 + Meta.mode]
    mov [rbx + Entry.mode], ax
    return

.known:
    xor r14d, r14d              ; r14 — длина цели симлинка
    cmp byte [r13 + Meta.kind], K_LINK
    jne .read
    sys readlinkat, rdx, rcx, &%$target, PATH
    test rax, rax
    cmovns r14, rax
.read:
    cmp byte [rbx + Entry.state], LIVE
    jne .set
    invoke meta_of, rbx, &%$was
    xor r15d, r15d              ; r15 — inode ещё не был известен
    cmp qword [%$was + Meta.ino], 0
    jne .compare
    mov rax, [r13 + Meta.ino]
    mov [%$was + Meta.ino], rax
    test rax, rax
    setnz r15b
.compare:
    ; Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
    test word [rbx + Entry.mode], TOUCHED
    jnz .changed
    invoke same_meta, &%$was, r13
    jne .changed
    invoke same_target, rbx, &%$target, r14
    jne .changed
    test r15d, r15d
    jz .done
    mov rax, [r13 + Meta.ino]
    mov [rbx + Entry.ino], rax
    invoke log_entry, r12
.done:
    return

.changed:
    cmp byte [r13 + Meta.kind], K_FILE
    jne .children
    ; Время вернули назад: под ним у пира ещё прежнее содержимое.
    mov rax, [r13 + Meta.mtime]
    cmp rax, [%$was + Meta.mtime]
    jl .swapped
    jne .children
    mov rax, [r13 + Meta.size]
    cmp rax, [%$was + Meta.size]
    jne .children
    mov rax, [r13 + Meta.ino]
    cmp rax, [%$was + Meta.ino]
    jne .swapped
    test word [rbx + Entry.mode], SWAPPED | TOUCHED
    jz .children
.swapped:
    or word [r13 + Meta.mode], SWAPPED
.children:
    cmp byte [rbx + Entry.kind], K_DIR
    jne .set
    cmp byte [r13 + Meta.kind], K_DIR
    je .set
    invoke bury_children, r12
    invoke unwatch, r12
.set:
    invoke set_entry, rbx, LIVE, r13, &%$target, r14
    invoke bump, r12
    return
endproc

; enter_path(длина пути, имя, его длина): дописывает имя к scan_path → новая длина, 0 — путь слишком длинный
enter_path:
    lea rax, [rdi + rdx + 2]
    cmp rax, PATH
    ja .no
    lea rax, [rdi + rdx]
    test rdi, rdi
    jz .copy
    mov byte [scan_path + rdi], '/'
    inc rdi
    inc rax
.copy:
    lea rcx, [rdx + 1]
    lea rdi, [scan_path + rdi]
    rep movsb
    ret
.no:
    xor eax, eax
    ret

; Есть ли у записи живые потомки
proc has_live_child
    each_child rdi, rcx
        entry rdx, rcx
        cmp byte [rdx + Entry.state], LIVE
        je .yes
    next_child rcx
    xor eax, eax
    return
.yes:
    mov eax, 1
    return
endproc

; scan_dir(Folder, номер, каталог, длина его пути в scan_path, что с ним по правилам, спускаться ли везде) → 0 или ошибка.
; Сверяет каталог с индексом; вниз идёт при последнем и туда, где ещё нет наблюдения.
proc scan_dir, rbx, r12, r13, r14, r15
    local %$folder
    local %$id
    local %$dir
    local %$base
    local %$up
    local %$full
    local %$mark                ; начало своего хвоста в subs
    local %$some                ; в каталоге что-то есть
    local %$gate
    local %$child
    local %$m, Meta_size
    frame
    mov [%$folder], rdi
    mov [%$id], rsi
    mov [%$dir], rdx
    mov [%$base], rcx
    mov [%$up], r8d
    mov [%$full], r9
    mov rax, [nsubs]
    mov [%$mark], rax
    mov byte [%$some], 0
    ; Наблюдение раньше чтения, иначе созданное между ними потеряется.
    invoke watch, [%$id], [%$dir]
.read:
    sys getdents64, [%$dir], &scratch, BLOCK
    test rax, rax
    js .failed
    jz .missing
    lea rbx, [scratch]          ; rbx — очередная запись каталога, r12 — конец прочитанных
    lea r12, [rbx + rax]
.name:
    lea r13, [rbx + Dent.name]  ; r13, r14 — имя и его длина
    invoke is_dot, r13
    je .step
    mov byte [%$some], 1
    invoke str_len, r13
    mov r14, rax
    invoke is_temp, r13, r14
    test eax, eax
    jz .ours
    cmp byte [starting], 0
    je .step
    invoke starts, r13, r14, ".mini-sync."
    jne .step
    sys unlinkat, [%$dir], r13, 0
    jmp .step
.ours:
    invoke enter_path, [%$base], r13, r14
    test rax, rax
    jz .step
    mov rcx, rax
    xor r8d, r8d
    cmp byte [rbx + Dent.type], DT_DIR
    sete r8b
    mov rdi, [%$folder]
    add rdi, Folder.rules
    invoke step, rdi, dword [%$up], &scan_path, rcx, r8
    mov [%$gate], eax
    cmp eax, SHUT
    je .shut
    invoke stat_at, [%$dir], r13, &%$m
    test rax, rax
    js .step
    cmp byte [%$m + Meta.kind], K_OTHER
    je .step
    invoke intern, [%$id], r13, r14
    mov [%$child], rax
    entry rcx, rax
    mov byte [rcx + Entry.seen], 1
    invoke observe, rax, &%$m, [%$dir], r13
    cmp byte [%$m + Meta.kind], K_DIR
    jne .step
    mov rdx, [subs]
    mov rcx, [nsubs]
    lea rdx, [rdx + rcx * Sub_size]
    mov eax, [%$child]
    mov [rdx + Sub.id], eax
    mov eax, [%$gate]
    mov [rdx + Sub.gate], eax
    inc qword [nsubs]
    jmp .step
.shut:
    invoke find_child, [%$id], r13, r14
    cmp eax, NIL
    je .step
    invoke hide, rax
.step:
    movzx eax, word [rbx + Dent.len]
    add rbx, rax
    cmp rbx, r12
    jb .name
    jmp .read

.missing:
    mov rax, [%$id]
    each_child rax, rbx
        entry r12, rbx
        cmp byte [r12 + Entry.seen], 0
        jne .seen
        invoke bury, rbx
.seen:
        mov byte [r12 + Entry.seen], 0
    next_child rbx

    mov rbx, [%$mark]           ; rbx — очередной подкаталог, r12 — конец хвоста
    mov r12, [nsubs]
.sub:
    cmp rbx, r12
    jae .settled
    mov rax, [subs]
    mov r13d, [rax + rbx * Sub_size + Sub.id]
    mov eax, [rax + rbx * Sub_size + Sub.gate]
    mov [%$gate], eax
    inc rbx
    entry r15, r13
    cmp qword [%$full], 0
    jne .open
    cmp dword [r15 + Entry.wd], 0
    jge .sub
.open:
    name_at rsi, r15
    sys openat, [%$dir], rsi, OPEN_DIR | O_NOFOLLOW, 0
    test rax, rax
    js .sub
    mov r14, rax                ; r14 — сам подкаталог
    name_at rsi, r15
    invoke enter_path, [%$base], rsi, byte [r15 + Entry.name_len]
    invoke scan_dir, [%$folder], r13, r14, rax, dword [%$gate], [%$full]
    mov r15, rax
    sys close, r14
    test r15, r15
    jns .sub
    ; Удалён посреди обхода: об этом скажет событие от родителя.
    cmp r15, -ENOENT
    je .sub
    invoke reason, r15
    invoke stop_folder, [%$folder], rax
    jmp .sub

.settled:
    ; Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
    cmp qword [jbuf + Buf.len], 64 << 10
    jbe .saved
    call save
.saved:
    mov rax, [%$mark]
    mov [nsubs], rax
    mov rbx, [%$id]
    entry rcx, rbx
    cmp byte [rcx + Entry.state], DEAD
    jne .done
    cmp byte [%$some], 0
    je .revive
    invoke has_live_child, rbx
    test eax, eax
    jz .done
.revive:
    invoke revive, rbx
.done:
    xor eax, eax
    return
.failed:
    mov rcx, [%$mark]
    mov [nsubs], rcx
    return
endproc

; open_id(номер) → каталог или ошибка
proc open_id, rbx
    local %$path, PATH
    frame
    mov rbx, rdi
    invoke path_of, rbx, &%$path
    invoke root_of, rbx
    folder rcx, rax
    invoke open_under, [rcx + Folder.root], &%$path
    return
endproc

drop_dir:
    mov rdi, -1
    xchg rdi, [dir_fd]
    mov dword [dir_id], NIL
    test rdi, rdi
    js .done
    sys close
.done:
    ret

; parent_dir(номер, создавать ли) → каталог, в котором он лежит, или ошибка.
; Подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
proc parent_dir, rbx, r12
    entry rax, rdi
    mov ebx, [rax + Entry.parent]
    mov r12d, esi
    mov rax, [dir_fd]
    cmp ebx, [dir_id]
    je .done
    invoke open_id, rbx
    cmp rax, -ENOENT
    jne .opened
    test r12d, r12d
    jz .done
    entry rcx, rbx
    cmp [rcx + Entry.parent], ebx
    je .done
    invoke parent_dir, rbx, 1
    test rax, rax
    js .done
    entry rcx, rbx
    name_at rsi, rcx
    sys mkdirat, rax, rsi, 0o755
    cmp rax, -EEXIST
    je .made
    test rax, rax
    js .done
.made:
    invoke open_id, rbx
.opened:
    test rax, rax
    js .done
    mov r12, rax
    call drop_dir
    mov [dir_id], ebx
    mov [dir_fd], r12
    mov rax, r12
.done:
    return
endproc

; has_files(номер папки) → есть ли в ней живые записи
has_files:
    mov rsi, rdi
    mov rdi, [nfolders]
.next:
    cmp rdi, [nents]
    jae .no
    entry rax, rdi
    cmp byte [rax + Entry.state], LIVE
    jne .step
    call root_of
    cmp rax, rsi
    je .yes
.step:
    inc rdi
    jmp .next
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; filled(каталог) → 1 — в нём что-то есть, 0 — пуст, меньше нуля — ошибка
proc filled, rbx, r12, r13, r14
    local %$dents, 400          ; двух точек и ещё одного имени достаточно
    frame
    mov rsi, rdi
    sys openat, AT_FDCWD, rsi, OPEN_DIR, 0
    test rax, rax
    js .done
    mov rbx, rax
    xor r12d, r12d
.read:
    sys getdents64, rbx, &%$dents, 400
    test rax, rax
    jle .close
    lea r13, [%$dents]
    lea r14, [r13 + rax]
.next:
    invoke is_dot, &r13 + Dent.name
    jne .some
    movzx eax, word [r13 + Dent.len]
    add r13, rax
    cmp r13, r14
    jb .next
    jmp .read
.some:
    inc r12d
.close:
    sys close, rbx
    mov rax, r12
.done:
    return
endproc

; alive(номер папки) → можно ли её сверять; если нет, останавливает.
; Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
proc alive, rbx, r12, r13
    local %$root, Stat_size
    local %$versions, Stat_size
    frame
    mov r13, rdi
    folder rbx, r13
    invoke filled, [rbx + Folder.root]
    mov r12, rax
    cmp rax, -ENOENT
    jne .judge
    invoke has_files, r13
    test eax, eax
    jnz .judge
    invoke make_parents, [rbx + Folder.root]
    sys mkdirat, AT_FDCWD, [rbx + Folder.root], 0o755
    mov r12, rax
.judge:
    test r12, r12
    jz .empty
    jns .same_fs
    cmp r12, -ENOENT
    je .disappeared
    invoke reason, r12
    mov rsi, rax
    jmp .stop
.empty:
    invoke has_files, r13
    test eax, eax
    jnz .emptied
.same_fs:
    ; Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
    sys newfstatat, AT_FDCWD, [rbx + Folder.root], &%$root, 0
    test rax, rax
    js .other_fs
    sys newfstatat, AT_FDCWD, &versions_dir, &%$versions, 0
    test rax, rax
    js .other_fs
    mov rax, [%$root + Stat.dev]
    cmp rax, [%$versions + Stat.dev]
    jne .other_fs
    mov eax, 1
    return
.emptied:
    load rsi, "folder became empty: not telling the peer to delete everything"
    jmp .stop
.disappeared:
    load rsi, "folder disappeared"
    jmp .stop
.other_fs:
    load rsi, "not on the same filesystem as old versions"
.stop:
    invoke stop_folder, rbx
    xor eax, eax
    return
endproc

rest_scan:
    invoke give_back, [subs]
    invoke give_back, [spare]
    cmp qword [ndirty], 0
    jne .quick
    invoke give_back, [dirty]
.quick:
    cmp qword [nquick], 0
    jne .done
    invoke give_back, [quick]
.done:
    ret

proc scan_all, rbx, r12, r13, r14
    xor r12d, r12d
.next:
    cmp r12, [nfolders]
    jae .done
    folder rbx, r12
    cmp byte [rbx + Folder.stopped], 0
    jne .step
    invoke alive, r12
    test eax, eax
    jz .step
    invoke open_id, r12
    mov r14, rax
    test rax, rax
    js .failed
    mov r13, rax
    invoke scan_dir, rbx, r12, r13, 0, OPEN, 1
    mov r14, rax
    sys close, r13
    test r14, r14
    jns .step
.failed:
    invoke reason, r14
    invoke stop_folder, rbx, rax
.step:
    inc r12
    jmp .next
.done:
    mov byte [rescan], 0
    mov byte [starting], 0
    call save
    return
endproc

; mark_dirty(номер)
proc mark_dirty, rbx
    mov rbx, rdi
    call mono_ms
    mov [last_event], rax
    cmp qword [first_event], 0
    jge .counting
    mov [first_event], rax
.counting:
    entry rcx, rbx
    cmp byte [rcx + Entry.dirty], 0
    jne .done
    mov byte [rcx + Entry.dirty], 1
    mov rax, [dirty]
    mov rcx, [ndirty]
    mov [rax + rcx * 4], ebx
    inc qword [ndirty]
.done:
    return
endproc

; in_git(номер) → внутри ли git: там важен порядок, ссылка не должна обогнать объекты, на которые указывает.
in_git:
    mov eax, edi
.up:
    mov edi, eax
    entry rcx, rdi
    mov eax, [rcx + Entry.parent]
    cmp eax, edi
    je .no
    entry rcx, rax
    movzx edx, byte [rcx + Entry.name_len]
    cmp edx, 4
    jb .up
    name_at rsi, rcx
    cmp dword [rsi + rdx - 4], '.git'
    jne .up
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; hurry(номер)
proc hurry, rbx
    mov rbx, rdi
    call in_git
    test eax, eax
    jnz .done
    invoke mark_dirty, rbx
    entry rcx, rbx
    cmp byte [rcx + Entry.hot], 0
    jne .done
    mov byte [rcx + Entry.hot], 1
    mov rax, [quick]
    mov rcx, [nquick]
    mov [rax + rcx * 4], ebx
    inc qword [nquick]
.done:
    return
endproc

; on_event(Event)
proc on_event, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r13d, [rbx + Event.mask]
    test r13d, IN_Q_OVERFLOW
    jnz .overflow
    mov eax, [rbx + Event.wd]
    cmp rax, [nwds]
    jae .done
    mov rdx, [wds]
    lea rdx, [rdx + rax * 4]
    mov r12d, [rdx]             ; r12 — каталог, в котором случилось
    cmp r12d, NIL
    je .done
    entry rcx, r12
    test r13d, IN_IGNORED
    jnz .ignored
    test r13d, IN_MOVE_SELF
    jz .name
    cmp [rcx + Entry.parent], r12d
    jne .name
    invoke unwatch, r12
    invoke mark_dirty, r12
    return
.overflow:
    mov byte [rescan], 1
    return
.ignored:
    mov dword [rdx], NIL
    mov dword [rcx + Entry.wd], -1
    mov edi, [rcx + Entry.parent]
    call mark_dirty
    return

.name:
    cmp dword [rbx + Event.len], 0
    je .done
    add rbx, Event.name         ; rbx и r14 — имя и его длина
    invoke str_len, rbx
    mov r14, rax
    test rax, rax
    jz .done
    invoke is_temp, rbx, r14
    test eax, eax
    jnz .done
    invoke find_child, r12, rbx, r14
    mov r15, rax
    cmp eax, NIL
    je .unknown
    test r13d, IN_ISDIR
    jz .file
    test r13d, IN_MOVED_FROM
    jz .check
    invoke unwatch, r15
    jmp .check
.file:
    entry rcx, r15
    cmp byte [rcx + Entry.state], LIVE
    jne .check
    invoke mark_dirty, r15
    test r13d, IN_MODIFY
    jz .settled
    entry rcx, r15
    or word [rcx + Entry.mode], TOUCHED
.settled:
    test r13d, IN_CLOSE_WRITE | IN_MOVED_TO
    jz .done
    invoke hurry, r15
    return
.unknown:
    ; Перед ATTRIB имя уже появлялось; без этого его даёт только временный файл без имени.
    test r13d, IN_DELETE | IN_MOVED_FROM | IN_ATTRIB
    jnz .done
.check:
    invoke path_of, r12, &scan_path
    invoke enter_path, rax, rbx, r14
    test rax, rax
    jz .done
    mov r15, rax                ; длина пути
    invoke root_of, r12
    folder rdi, rax
    add rdi, Folder.rules
    xor ecx, ecx
    test r13d, IN_ISDIR
    setnz cl
    invoke gate, rdi, &scan_path, r15, rcx
    cmp eax, SHUT
    je .done
    invoke mark_dirty, r12
    ; Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
    test r13d, IN_ISDIR
    jnz .done
    test r13d, IN_CLOSE_WRITE
    jz .done
    invoke intern, r12, rbx, r14
    invoke hurry, rax
.done:
    return
endproc

proc read_events, rbx, r12
.read:
    sys read, [events], &scratch, BLOCK
    test rax, rax
    jle .done
    lea rbx, [scratch]
    lea r12, [rbx + rax]
.next:
    invoke on_event, rbx
    mov eax, [rbx + Event.len]
    lea rbx, [rbx + rax + Event.name]
    cmp rbx, r12
    jb .next
    jmp .read
.done:
    return
endproc

; scan_one(номер файла) → 0, если смотреть надо весь каталог
proc scan_one, rbx, r12, r13, r14
    local %$m, Meta_size
    frame
    mov rbx, rdi
    invoke parent_dir, rbx, 0
    test rax, rax
    js .no
    mov r12, rax
    entry r14, rbx
    name_at r13, r14
    invoke stat_at, r12, r13, &%$m
    cmp rax, -ENOENT
    je .gone
    test rax, rax
    js .no
    cmp byte [%$m + Meta.kind], K_DIR
    je .no
    cmp byte [%$m + Meta.kind], K_OTHER
    je .gone
    invoke observe, rbx, &%$m, r12, r13
    mov edi, [r14 + Entry.parent]
    call revive
    jmp .yes
.gone:
    invoke bury, rbx
.yes:
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; Отмечает в folder_ok, какие папки можно сверять.
proc alive_folders, rbx
    xor ebx, ebx
.next:
    cmp rbx, [nfolders]
    jae .done
    folder rcx, rbx
    xor eax, eax
    cmp byte [rcx + Folder.stopped], 0
    jne .mark
    invoke alive, rbx
.mark:
    mov [folder_ok + rbx], al
    inc rbx
    jmp .next
.done:
    return
endproc

proc flush_quick, rbx, r12, r13
    call alive_folders
    xor ebx, ebx
    xor r12d, r12d              ; scan_one в этот список ничего не добавляет
    xchg r12, [nquick]
.next:
    cmp rbx, r12
    jae .done
    mov rax, [quick]
    mov r13d, [rax + rbx * 4]
    inc rbx
    invoke root_of, r13
    cmp byte [folder_ok + rax], 0
    je .next
    invoke scan_one, r13
    test eax, eax
    jnz .next
    entry rcx, r13
    mov edi, [rcx + Entry.parent]
    call mark_dirty
    jmp .next
.done:
    lea rsi, [r12 * 4]
    invoke release, [quick]
    call drop_dir
    call save
    return
endproc

proc flush_dirty, rbx, r12, r13, r14, r15
    local %$list
    local %$len                 ; длина пути в scan_path
    frame
    mov qword [first_event], -1
    call alive_folders
    mov rax, [dirty]
    mov [%$list], rax
    xchg rax, [spare]
    mov [dirty], rax
    xor ebx, ebx
    xor r12d, r12d
    xchg r12, [ndirty]
.next:
    cmp rbx, r12
    jae .done
    mov rax, [%$list]
    mov r13d, [rax + rbx * 4]
    inc rbx
    entry r14, r13
    mov byte [r14 + Entry.dirty], 0
    mov byte [r14 + Entry.hot], 0
    invoke root_of, r13
    cmp byte [folder_ok + rax], 0
    je .next
    folder r15, rax
    cmp byte [r14 + Entry.kind], K_DIR
    je .dir
    invoke scan_one, r13
    test eax, eax
    jnz .next
.above:
    mov edi, [r14 + Entry.parent]
    call mark_dirty
    jmp .next
.dir:
    invoke path_of, r13, &scan_path
    mov [%$len], rax
    invoke open_id, r13
    test rax, rax
    js .failed
    push rax
    invoke gate, &r15 + Folder.rules, &scan_path, [%$len], 1
    mov r8, rax
    invoke scan_dir, r15, r13, [rsp], [%$len], r8, 0
    pop rdi
    push rax
    sys close
    pop rax
    test rax, rax
    jns .next
.failed:
    cmp [r14 + Entry.parent], r13d
    je .next
    cmp byte [r14 + Entry.state], LIVE
    je .above
    jmp .next
.done:
    lea rsi, [r12 * 4]
    invoke release, [%$list]
    call drop_dir
    call save
    return
endproc
