; mini-sync: один поток, poll на события ФС, пира и управляющий сокет.

%include "ms.inc"
%include "start.asm"
%include "lib.asm"
%include "sys.asm"
%include "time.asm"
%include "rules.asm"
%include "config.asm"
%include "check.asm"
%include "index.asm"
%include "scan.asm"
%include "pull.asm"
%include "net.asm"

SETTLE equ 1000
SETTLE_MOST equ 10000
; Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
EVENTS_EVERY equ 250
RECONNECT equ 15000
TICK equ 60000
RESCAN equ 3600000
CLEANUP equ 86400000

struc Row
    .files resd 1
    .need resd 1
    .errors resd 1
    .conflicts resd 1
endstruc

struc Version
    .key resq 1
    .at resq 1
    .name resq 1
endstruc

section .bss
alignb 8
self: resq 1                    ; argv
file: resq 1                    ; файл настройки
config_err: resb Buf_size
default_file: resb 2 * PATH
host: resb 6 * 65
lock_path: resb 2 * PATH
journal_path: resb 2 * PATH
address: resb UnixAddr_size
alignb 8
rows: resb Row_size << 16

section .text

; ---- Управление ----

; put_status(Buf)
proc put_status, rbx, r12, r13, r14, r15
    local %$copies, Buf_size    ; номера копий-конфликтов
    local %$path, PATH
    local %$last_parent
    frame
    mov rbx, rdi
    mov qword [%$copies + Buf.p], 0
    mov qword [%$copies + Buf.len], 0
    xor r12d, r12d              ; сколько наблюдений
    mov rcx, [wds]
    mov rdx, [nwds]
.watch:
    test rdx, rdx
    jz .head
    dec rdx
    cmp dword [rcx + rdx * 4], NIL
    je .watch
    inc r12
    jmp .watch
.head:
    call all_sent
    load r13, "syncing"
    test eax, eax
    jz .not_online
    load r13, "online"
.not_online:
    cmp byte [greeted], 0
    jne .greeted
    load r13, "offline"
.greeted:
    print rbx, `peer=%s watches=%u pending=%u\n`, r13, r12, [ndirty]
    cmp qword [config_err + Buf.len], 0
    je .inotify
    print rbx, `    previous config stays in force: %s\n`, [config_err + Buf.p]
.inotify:
    cmp qword [watch_err], 0
    je .count
    print rbx, `    inotify: %m\n`, [watch_err]

.count:
    mov rdx, [nfolders]
    shl rdx, 4
    invoke fill, &rows, 0, rdx
    invoke has, [names + Buf.p], [names + Buf.len], ".sync-conflict-"
    mov r15d, eax               ; r15 — есть ли такие имена вообще
    mov r12, [nfolders]
    mov dword [%$last_parent], NIL
.entry:
    cmp r12, [nents]
    jae .needs
    entry r13, r12
    cmp byte [r13 + Entry.state], LIVE
    jne .step
    cmp byte [r13 + Entry.kind], K_DIR
    je .step
    ; Соседи обычно из одного каталога.
    mov eax, [r13 + Entry.parent]
    cmp eax, [%$last_parent]
    je .same_folder
    mov [%$last_parent], eax
    invoke root_of, rax
    shl rax, 4
    lea r14, [rows + rax]
.same_folder:
    inc dword [r14 + Row.files]
    test r15d, r15d
    jz .step
    name_at rdi, r13
    invoke has, rdi, byte [r13 + Entry.name_len], ".sync-conflict-"
    test eax, eax
    jz .step
    inc dword [r14 + Row.conflicts]
    invoke put32, &%$copies, r12
.step:
    inc r12
    jmp .entry

.needs:
    mov r13, [needs]
    mov r12, [nneeds]
.need:
    test r12, r12
    jz .folders
    cmp byte [r13 + Need.st], DONE
    je .need_step
    mov edi, [r13 + Need.id]
    call root_of
    shl rax, 4
    inc dword [rows + rax + Row.need]
    cmp byte [r13 + Need.st], FAILED
    jne .need_step
    inc dword [rows + rax + Row.errors]
.need_step:
    add r13, Need_size
    dec r12
    jmp .need

.folders:
    xor r12d, r12d              ; r12 — номер папки, r13 — она сама, r14 — её строка
.folder:
    cmp r12, [nfolders]
    jae .done
    folder r13, r12
    mov r14, r12
    shl r14, 4
    add r14, rows
    invoke show, [r13 + Folder.name]
    load rcx, "ok"
    load rdx, "stopped"
    cmp byte [r13 + Folder.stopped], 0
    cmovne rcx, rdx
    mov r8d, [r14 + Row.files]
    mov r9d, [r14 + Row.need]
    mov r10d, [r14 + Row.errors]
    print rbx, "%-32s %-10s files=%-7u need=%-5u errors=%u", rax, rcx, r8, r9, r10
    mov ecx, [r14 + Row.conflicts]
    test ecx, ecx
    jz .end_line
    print rbx, "  conflicts=%u ⚠ RESOLVE", rcx
.end_line:
    print rbx, `\n`
    cmp byte [r13 + Folder.stopped], 0
    je .copies
    print rbx, `    %s\n`, &r13 + Folder.err
.copies:
    xor r14d, r14d
.copy:
    mov rax, [%$copies + Buf.len]
    shr rax, 2
    cmp r14, rax
    jae .failures
    mov rax, [%$copies + Buf.p]
    mov r15d, [rax + r14 * 4]
    inc r14
    invoke root_of, r15
    cmp rax, r12
    jne .copy
    invoke path_of, r15, &%$path
    print rbx, `    %s\n`, &%$path
    jmp .copy
.failures:
    mov r14, [needs]
    mov r15, [nneeds]
.failure:
    test r15, r15
    jz .next_folder
    cmp byte [r14 + Need.st], FAILED
    jne .failure_step
    mov edi, [r14 + Need.id]
    call root_of
    cmp rax, r12
    jne .failure_step
    invoke path_of, dword [r14 + Need.id], &%$path
    print rbx, `    %s: %m\n`, &%$path, [r14 + Need.err]
.failure_step:
    add r14, Need_size
    dec r15
    jmp .failure
.next_folder:
    inc r12
    jmp .folder
.done:
    invoke free_buf, &%$copies
    return
endproc

; put_list(Buf, имя папки): пути всего, что в ней есть
proc put_list, rbx, r12, r13, r14
    local %$path, PATH
    frame
    mov rbx, rdi
    invoke same_name, rsi
    mov r12, rax
    mov r13, [nfolders]
.next:
    cmp r13, [nents]
    jae .done
    entry r14, r13
    cmp byte [r14 + Entry.state], LIVE
    jne .step
    invoke root_of, r13
    cmp rax, r12
    jne .step
    invoke path_of, r13, &%$path
    invoke put, rbx, &%$path, rax
    load rcx, `/\n`
    load rdx, `\n`
    cmp byte [r14 + Entry.kind], K_DIR
    cmovne rcx, rdx
    print rbx, "%s", rcx
.step:
    inc r13
    jmp .next
.done:
    return
endproc
; same_name(строка) → номер папки с таким именем или -1
same_name:
    call str_len
    invoke same_folder, rdi, rax
    ret

; control(соединение)
proc control, rbx, r12, r13
    local %$wait, 16
    local %$line, 1024
    local %$out, Buf_size
    frame
    mov rbx, rdi
    mov qword [%$out + Buf.p], 0
    mov qword [%$out + Buf.len], 0
    mov qword [%$wait], 1
    mov qword [%$wait + 8], 0
    sys setsockopt, rbx, SOL_SOCKET, SO_RCVTIMEO, &%$wait, 16
    sys setsockopt, rbx, SOL_SOCKET, SO_SNDTIMEO, &%$wait, 16
    xor r12d, r12d              ; r12 — сколько прочитано
.read:
    mov byte [%$line + r12], 0
    invoke find, &%$line, 10, r12
    test rax, rax
    jnz .parse
    mov edx, 1023
    sub rdx, r12
    jz .parse
    sys read, rbx, &%$line + r12, rdx
    ; Ожидание сокета прерывает и ядро: сном ноутбука, закрытием io_uring.
    cmp rax, -EINTR
    je .read
    test rax, rax
    jle .parse
    add r12, rax
    jmp .read
.parse:
    invoke upto, &%$line, 10
    mov byte [rdi + rax], 0
    invoke upto, rdi, ' '
    lea r13, [rdi + rax]        ; r13 — что после пробела
    cmp byte [r13], 0
    je .no_argument
    mov byte [r13], 0
    inc r13
    invoke same_text, rdi, "list"
    jne .no_argument
    invoke put_list, &%$out, r13
    jmp .answer
.no_argument:
    invoke same_text, &%$line, "status"
    je .status
    invoke same_text, &%$line, "rescan"
    je .rescan
    print &%$out, `?\n`
    jmp .answer
.status:
    invoke put_status, &%$out
    jmp .answer
.rescan:
    mov byte [rescan], 1
    print &%$out, `ok\n`
.answer:
    invoke write_all, rbx, [%$out + Buf.p], [%$out + Buf.len]
    invoke free_buf, &%$out
    sys close, rbx
    return
endproc

; Путь управляющего сокета — в address.
socket_address:
    mov word [address + UnixAddr.family], AF_UNIX
    text &address + UnixAddr.path, 108, "%s/sock", &state_dir
    cmp rax, 108
    jae .long
    ret
.long:
    die "%s: path is too long for a socket", &state_dir

; ask_daemon(команда, её аргумент или 0)
proc ask_daemon, rbx, r12, r13
    local %$line, Buf_size
    frame
    mov r12, rdi
    mov r13, rsi
    call socket_address
    sys socket, AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0
    mov rbx, rax
    sys connect, rbx, &address, UnixAddr_size
    test rax, rax
    js .silent
    mov qword [%$line + Buf.p], 0
    mov qword [%$line + Buf.len], 0
    print &%$line, "%s", r12
    test r13, r13
    jz .send
    print &%$line, " %s", r13
.send:
    print &%$line, `\n`
    invoke write_all, rbx, [%$line + Buf.p], [%$line + Buf.len]
.read:
    sys read, rbx, &scratch, BLOCK
    test rax, rax
    jle .done
    mov rdx, rax
    invoke write_all, 1, &scratch, rdx
    jmp .read
.done:
    return
.silent:
    die "daemon does not respond: %m", rax
endproc

; ---- Старые версии ----

by_age:
    mov rax, [rdi + Version.key]
    cmp rax, [rsi + Version.key]
    jne .done
    mov rax, [rdi + Version.at]
    cmp rax, [rsi + Version.at]     ; время неотрицательно, поэтому сравнивается как и ключ
.done:
    seta al
    setb cl
    sub al, cl
    movsx eax, al
    ret

; clean_versions(каталог): прореживает архив — первый час по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
proc clean_versions, rbx, r12, r13, r14, r15
    local %$names, Names_size
    local %$found, Buf_size
    local %$version, Version_size
    local %$path, 2 * PATH
    local %$now
    frame
    mov r15, rdi
    invoke open_names, r15, &%$names
    test eax, eax
    jz .done
    mov qword [%$found + Buf.p], 0
    mov qword [%$found + Buf.len], 0
    mov rbx, [%$names + Names.list]
    mov r12, [%$names + Names.n]
.name:
    test r12, r12
    jz .thin
    dec r12
    mov r13, [rbx + Name.text]
    mov r14, [rbx + Name.type]
    add rbx, Name_size
    cmp r14, DT_DIR
    jne .file
    text &%$path, 2 * PATH, "%s/%s", r15, r13
    cmp rax, 2 * PATH
    jae .name
    invoke clean_versions, &%$path
    sys unlinkat, AT_FDCWD, &%$path, AT_REMOVEDIR
    jmp .name
.file:
    invoke str_len, r13
    invoke find_last, r13, '~', rax
    test rax, rax
    jz .name
    mov r14, rax                ; r14 — метка времени в имени
    invoke str_len, r14
    cmp rax, 16
    jb .name
    invoke parse_stamp, &r14 + 1
    test rax, rax
    js .name
    mov [%$version + Version.at], rax
    mov [%$version + Version.name], r13
    mov rsi, r14
    sub rsi, r13
    invoke xxh64, r13, rsi, 0
    mov r13, rax
    add r14, 16
    invoke str_len, r14
    invoke xxh64, r14, rax, r13
    mov [%$version + Version.key], rax
    invoke put, &%$found, &%$version, Version_size
    jmp .name

.thin:
    mov rax, [%$found + Buf.len]
    xor edx, edx
    mov ecx, Version_size
    div rcx
    mov r12, rax
    invoke sort, [%$found + Buf.p], r12, Version_size, &by_age
    invoke clock_now, CLOCK_REALTIME
    mov [%$now], rax
    mov rbx, [%$found + Buf.p]
    xor r13d, r13d              ; r13 — последняя оставленная
.version:
    test r12, r12
    jz .free
    dec r12
    mov r14, rbx
    add rbx, Version_size
    mov rax, [%$now]
    sub rax, [r14 + Version.at]
    cmp rax, 30 * 86400
    jg .drop
    mov ecx, 86400              ; rcx — как часто оставлять
    mov edx, 3600
    cmp rax, 86400
    cmovl ecx, edx
    mov edx, 30
    cmp rax, 3600
    cmovl ecx, edx
    test r13, r13
    jz .keep
    mov rax, [r13 + Version.key]
    cmp rax, [r14 + Version.key]
    jne .keep
    mov rax, [r14 + Version.at]
    sub rax, [r13 + Version.at]
    cmp rax, rcx
    jl .drop
.keep:
    mov r13, r14
    jmp .version
.drop:
    text &%$path, 2 * PATH, "%s/%s", r15, [r14 + Version.name]
    cmp rax, 2 * PATH
    jae .version
    sys unlinkat, AT_FDCWD, &%$path, 0
    jmp .version
.free:
    invoke free_buf, &%$found
    invoke close_names, &%$names
.done:
    return
endproc

; ---- Настройка ----

; Начинает заново с новой настройкой; негодная не меняет ничего.
proc reload, rbx
    local %$new, Config_size
    local %$err, Buf_size
    frame
    mov qword [%$err + Buf.p], 0
    mov qword [%$err + Buf.len], 0
    mov rbx, [arena + Buf.len]
    invoke draft_config, [file], [cfg + Config.name], &%$new, &%$err
    mov [arena + Buf.len], rbx
    test eax, eax
    jz .keep
    mov rax, [%$new + Config.hash]
    cmp rax, [cfg + Config.hash]
    jne .restart
.keep:
    mov rdx, [%$err + Buf.len]
    test rdx, rdx
    jz .store
    cmp rdx, [config_err + Buf.len]
    jne .tell
    invoke same_bytes, [%$err + Buf.p], [config_err + Buf.p], rdx
    je .store
.tell:
    say "previous config stays in force: %s", [%$err + Buf.p]
.store:
    invoke free_buf, &config_err
    invoke copy, &config_err, &%$err, Buf_size
    return
.restart:
    invoke disconnect, E_CONFIG, 1
    call save
    invoke restart, [self]
    die "restart: %m", rax
endproc

; watch_config → дескриптор: следит за каталогом файла настройки;
; отдельно, потому что он может быть и синхронизируемым.
proc watch_config, rbx
    local %$path, PATH
    frame
    invoke real_path, [file], &%$path
    test eax, eax
    jnz .resolved
    text &%$path, PATH, "%s", [file]
.resolved:
    invoke str_len, &%$path
    invoke find_last, rdi, '/', rax
    test rax, rax
    jz .here
    mov byte [rax + 1], 0
    jmp .watch
.here:
    mov word [%$path], '.'
.watch:
    sys inotify_init1, IN_NONBLOCK | IN_CLOEXEC
    mov rbx, rax
    sys inotify_add_watch, rbx, &%$path, IN_CLOSE_WRITE | IN_MOVED_TO
    mov rax, rbx
    return
endproc

; watch_wakes → готов к чтению, когда машина проснулась или часы перевели.
proc watch_wakes, rbx
    local %$never, 32
    frame
    sys timerfd_create, CLOCK_REALTIME, O_NONBLOCK | O_CLOEXEC
    mov rbx, rax
    xor eax, eax
    mov [%$never], rax
    mov [%$never + 8], rax
    mov [%$never + 24], rax
    bts rax, 33
    mov [%$never + 16], rax
    sys timerfd_settime, rbx, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &%$never, 0
    mov rax, rbx
    return
endproc
TFD_TIMER_ABSTIME equ 1
TFD_TIMER_CANCEL_ON_SET equ 2
IN_NONBLOCK equ O_NONBLOCK
IN_CLOEXEC equ O_CLOEXEC

; ---- Соединения ----

PEER_SOCKET equ SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC

proc dial, rbx
    sys socket, AF_INET, PEER_SOCKET, 0
    test rax, rax
    js .done
    mov rbx, rax
    invoke tune, rbx
    sys connect, rbx, &cfg + Config.peer_addr, InetAddr_size
    test rax, rax
    jns .started
    cmp rax, -EINPROGRESS
    je .started
    sys close, rbx
    return
.started:
    mov [peer + Peer.fd], rbx
.done:
    return
endproc

; on_socket(события) → 0 или ошибка
proc on_socket
    local %$error
    local %$size
    frame
    cmp byte [peer + Peer.connected], 0
    je .connected
    test edi, ~POLLOUT
    jz .nothing
    call receive_all
    return
.connected:
    mov qword [%$error], 0
    mov qword [%$size], 4
    sys getsockopt, [peer + Peer.fd], SOL_SOCKET, SO_ERROR, &%$error, &%$size
    movsxd rax, dword [%$error]
    neg rax
    jnz .done
    call greet
.nothing:
    xor eax, eax
.done:
    return
endproc

; accept_peer(слушающий сокет)
proc accept_peer, rbx, r12
    local %$from, InetAddr_size
    local %$size
    frame
    mov rbx, rdi
.next:
    mov qword [%$size], InetAddr_size
    sys accept4, rbx, &%$from, &%$size, SOCK_NONBLOCK | SOCK_CLOEXEC
    test rax, rax
    js .done
    mov r12, rax
    mov eax, [%$from + InetAddr.ip]
    cmp eax, [cfg + Config.peer_addr + InetAddr.ip]
    jne .refuse
    ; Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
    cmp qword [me], 0
    je .take
    cmp byte [peer + Peer.connected], 0
    je .take
    cmp byte [greeted], 0
    jne .take
    cmp byte [peer + Peer.incoming], 0
    jne .take
.refuse:
    sys close, r12
    jmp .next
.take:
    ; Старое соединение могло остаться от уснувшего ноутбука.
    invoke disconnect, E_CLOSED, 1
    invoke tune, r12
    mov [peer + Peer.fd], r12
    mov byte [peer + Peer.incoming], 1
    call greet
    jmp .next
.done:
    return
endproc

; start_listening → сокет или -1
proc start_listening, rbx
    local %$one
    frame
    sys socket, AF_INET, PEER_SOCKET, 0
    mov rbx, rax
    mov qword [%$one], 1
    sys setsockopt, rbx, SOL_SOCKET, SO_REUSEADDR, &%$one, 4
    sys bind, rbx, &cfg + Config.addr, InetAddr_size
    test rax, rax
    js .failed
    sys listen, rbx, 8
    test rax, rax
    js .failed
    mov rax, rbx
    return
.failed:
    sys close, rbx
    mov rax, -1
    return
endproc

; ---- Главный цикл ----

; Не позже этого срока: rax — ближайший срок
%macro by 1
    mov rcx, %1
    cmp rax, rcx
    cmovg rax, rcx
%endmacro

; settle_due → когда разбирать изменённое. Портит только rax и rcx.
settle_due:
    mov rax, [last_event]
    add rax, SETTLE
    mov rcx, [first_event]
    add rcx, SETTLE_MOST
    cmp rax, rcx
    cmovg rax, rcx
    ret

; run(управляющий сокет): не возвращается
proc run
    local %$ctl
    local %$listener
    local %$config_events
    local %$waker
    local %$now
    local %$tick
    local %$next_scan
    local %$cleanup
    local %$next_dial
    local %$next_events
    local %$pace
    local %$next_bind
    local %$config_due          ; меньше нуля — файл не менялся
    local %$first_redial
    local %$redial
    local %$wait, 16
    local %$fds, 6 * PollFd_size
    frame
    mov [%$ctl], rdi
    call allow_more_files
    call watch_config
    mov [%$config_events], rax
    call watch_wakes
    mov [%$waker], rax
    mov qword [%$listener], -1

    xor r12d, r12d
    mov rbx, [folders]
    mov r13, [nfolders]
.sum:
    invoke str_len, [rbx + Folder.name]
    invoke xxh64, rdi, rax, r12
    invoke sum_rules, &rbx + Folder.rules, rax
    mov r12, rax
    add rbx, Folder_size
    dec r13
    jnz .sum
    invoke set_rules_hash, r12
    call scan_all

    call mono_ms
    mov [%$cleanup], rax
    mov [%$next_dial], rax
    mov [%$next_events], rax
    mov [%$next_bind], rax
    mov [%$config_due], rax
    lea rcx, [rax + TICK]
    mov [%$tick], rcx
    lea rcx, [rax + RESCAN]
    mov [%$next_scan], rcx
    mov qword [%$pace], 0
    ; Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
    mov eax, 2000
    mov ecx, 1000
    cmp qword [me], 0
    cmovne eax, ecx
    mov [%$first_redial], rax
    mov [%$redial], rax

.loop:
    call mono_ms
    mov [%$now], rax
    mov rbx, rax                ; rbx — время начала круга

    ; Адрес может появиться позже программы: сеть при включении поднимается не сразу.
    cmp qword [%$listener], 0
    jge .tick
    cmp rbx, [%$next_bind]
    jl .tick
    lea rax, [rbx + RECONNECT]
    mov [%$next_bind], rax
    call start_listening
    mov [%$listener], rax

.tick:
    cmp rbx, [%$tick]
    jl .scan
    lea rax, [rbx + TICK]
    mov [%$tick], rax
    mov rax, [folders]
    mov rcx, [nfolders]
.wake:
    mov dl, [rax + Folder.stopped]
    or [rescan], dl
    mov byte [rax + Folder.stopped], 0
    add rax, Folder_size
    dec rcx
    jnz .wake
    call retry_failed
    call rest_scan
    call rest_pull
    call rest_net
    cmp qword [jbuf + Buf.len], 0
    jne .scratch
    invoke give_back, [jbuf + Buf.p]
.scratch:
    sys madvise, &scratch, BLOCK, MADV_DONTNEED

.scan:
    cmp byte [rescan], 0
    jne .rescan
    cmp rbx, [%$next_scan]
    jl .cleanup
.rescan:
    lea rax, [rbx + RESCAN]
    mov [%$next_scan], rax
    call scan_all

.cleanup:
    cmp rbx, [%$cleanup]
    jl .config
    lea rax, [rbx + CLEANUP]
    mov [%$cleanup], rax
    invoke clean_versions, &versions_dir

.config:
    mov rax, [%$config_due]
    test rax, rax
    js .quick
    cmp rbx, rax
    jl .quick
    mov qword [%$config_due], -1
    call reload

.quick:
    cmp qword [nquick], 0
    je .dirty
    call flush_quick
.dirty:
    cmp qword [first_event], 0
    jl .dial
    call settle_due
    cmp rbx, rax
    jl .dial
    call flush_dirty
    call retry_failed

.dial:
    cmp qword [peer + Peer.fd], 0
    jge .exchange
    cmp rbx, [%$next_dial]
    jl .exchange
    lea rax, [rbx + RECONNECT]
    mov [%$next_dial], rax
    call dial
.exchange:
    cmp byte [greeted], 0
    je .send
    call pull
    call feed
.send:
    cmp byte [peer + Peer.connected], 0
    je .due
    call queued
    test rax, rax
    jz .due
    call send_all
    test rax, rax
    jns .due
    invoke disconnect, rax, 1

.due:
    mov rax, [%$tick]
    by [%$next_scan]
    by [%$cleanup]
    mov r12, rax                ; r12 — когда проснуться, если ничего не случится
    cmp qword [first_event], 0
    jl .due_dial
    call settle_due
    by r12
    mov r12, rax
.due_dial:
    mov rax, r12
    cmp qword [peer + Peer.fd], 0
    jge .due_bind
    by [%$next_dial]
.due_bind:
    cmp qword [%$listener], 0
    jge .due_config
    by [%$next_bind]
.due_config:
    cmp qword [%$config_due], 0
    jl .due_commit
    by [%$config_due]
.due_commit:
    cmp qword [nready], 0
    je .due_events
    cmp byte [peer + Peer.has_synced], 0
    je .due_events
    mov rdx, [ready_at]
    add rdx, COMMIT_EVERY
    by rdx
.due_events:
    mov r13, [events]           ; r13 — следить ли за очередью inotify
    cmp rbx, [%$next_events]
    jge .calm
    mov r13, -1
    by [%$next_events]
.calm:
    mov r12, rax
    ; Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
    cmp byte [rescan], 0
    jne .at_once
    cmp byte [greeted], 0
    je .poll
    call queued
    test rax, rax
    jnz .poll
    call more_to_send
    test eax, eax
    jz .poll
.at_once:
    mov r12, rbx

.poll:
%macro wait_for 3 ; номер, дескриптор, события
    mov rax, %2
    mov [%$fds + %1 * PollFd_size + PollFd.fd], eax
    mov dword [%$fds + %1 * PollFd_size + PollFd.events], %3    ; вместе с revents
%endmacro
    call queued
    mov ecx, POLLIN
    mov edx, POLLIN | POLLOUT
    test rax, rax
    cmovnz ecx, edx
    mov edx, POLLOUT
    cmp byte [peer + Peer.connected], 0
    cmove ecx, edx
    wait_for 0, r13, POLLIN
    wait_for 1, [%$ctl], POLLIN
    wait_for 2, [%$listener], POLLIN
    wait_for 3, [peer + Peer.fd], ecx
    wait_for 4, [%$config_events], POLLIN
    wait_for 5, [%$waker], POLLIN
    call mono_ms
    sub r12, rax
    mov eax, 0
    cmovs r12, rax
    over r12, 1000
    mov [%$wait], rax
    imul rdx, rdx, 1000000
    mov [%$wait + 8], rdx
    sys ppoll, &%$fds, 6, &%$wait, 0, 0

%macro happened 1
    cmp word [%$fds + %1 * PollFd_size + PollFd.revents], 0
%endmacro
    happened 5
    je .events
    sys read, [%$waker], &scratch, 8
    ; Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
    invoke disconnect, E_WOKE, 1
    call mono_ms
    mov [%$next_dial], rax
    mov rax, [%$first_redial]
    mov [%$redial], rax
    jmp .loop
.events:
    happened 0
    je .config_event
    call read_events
    call mono_ms
    mov rcx, [%$next_events]
    add rcx, EVENTS_EVERY
    mov rdx, [%$pace]
    lea rdx, [rdx * 2 + 1]
    mov r8d, EVENTS_EVERY
    cmp rdx, r8
    cmovg rdx, r8
    mov r8d, 0
    cmp rax, rcx
    cmovg rdx, r8
    mov [%$pace], rdx
    add rax, rdx
    mov [%$next_events], rax

.config_event:
    happened 4
    je .control
.drain:
    sys read, [%$config_events], &scratch, BLOCK
    test rax, rax
    jg .drain
    call mono_ms
    add rax, SETTLE
    mov [%$config_due], rax

.control:
    happened 1
    je .peer
    sys accept4, [%$ctl], 0, 0, SOCK_CLOEXEC
    test rax, rax
    js .peer
    invoke control, rax

.peer:
    happened 3
    je .accept
    movzx edi, word [%$fds + 3 * PollFd_size + PollFd.revents]
    call on_socket
    test rax, rax
    jns .accept
    mov r12, rax
    mov al, [greeted]
    or al, [peer + Peer.incoming]
    jz .redial
    mov rax, [%$first_redial]
    mov [%$redial], rax
.redial:
    call mono_ms
    mov rcx, [%$redial]
    add rax, rcx
    mov [%$next_dial], rax
    add rcx, rcx
    mov eax, RECONNECT
    cmp rcx, rax
    cmovg rcx, rax
    mov [%$redial], rcx
    invoke disconnect, r12, 1

.accept:
    happened 2
    je .loop
    invoke accept_peer, [%$listener]
    jmp .loop
endproc

; ---- Запуск ----

; make_all(каталог): вместе с каталогами над ним
proc make_all, rbx
    mov rbx, rdi
    call make_parents
    sys mkdirat, AT_FDCWD, rbx, 0o755
    test rax, rax
    jns .done
    cmp rax, -EEXIST
    jne .failed
.done:
    return
.failed:
    die "%s: %m", rbx, rax
endproc

; run_program(argc, argv) → код выхода
proc run_program, rbx, r12, r13, r14, r15
    local %$old, Config_size
    local %$new, Config_size
    local %$err, Buf_size
    local %$ignore, 32
    frame
    mov r12, rdi
    mov rbx, rsi
    mov [self], rsi
    mov qword [%$err + Buf.p], 0
    mov qword [%$err + Buf.len], 0
    call init_dirs
    text &default_file, 2 * PATH, "%s/.config/mini-sync/config", [home]
    lea rax, [default_file]
    mov [file], rax
    sys uname, &host
    lea r13, [host + 65]        ; r13 — имя этой машины
    invoke upto, r13, '.'
    mov byte [r13 + rax], 0
.option:
    add rbx, 8                  ; rbx — очередной аргумент, r12 — сколько их вместе с именем программы
    cmp r12, 2
    jle .command
    invoke same_text, [rbx], "-c"
    je .file
    invoke same_text, [rbx], "-n"
    jne .command
    mov r13, [rbx + 8]
    jmp .option_done
.file:
    mov rax, [rbx + 8]
    mov [file], rax
.option_done:
    add rbx, 8
    sub r12, 2
    jmp .option

.command:
    cmp r12, 2
    jl .usage
    mov r14, [rbx]              ; r14 — команда
    jne .list
    invoke same_text, r14, "run"
    je .run
    invoke same_text, r14, "check"
    je .check
    invoke same_text, r14, "status"
    je .ask
    invoke same_text, r14, "rescan"
    je .ask
.usage:
    say "mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan"
    mov eax, 2
    return

.ask:
    invoke ask_daemon, r14, 0
    xor eax, eax
    return

.list:
    cmp r12, 3
    jne .usage
    invoke same_text, r14, "list"
    jne .usage
    mov r15, [rbx + 8]
    invoke str_len, r15
.cut_slash:
    test rax, rax
    jz .folder
    dec rax
    cmp byte [r15 + rax], '/'
    jne .folder
    mov byte [r15 + rax], 0
    jmp .cut_slash
.folder:
    ; Оболочка раскрывает `~/` сама.
    invoke same_text, r15, [home]
    je .home
    invoke below, [home], r15
    test rax, rax
    cmovnz r15, rax
    jmp .ask_list
.home:
    load r15, ""
.ask_list:
    invoke ask_daemon, r14, r15
    xor eax, eax
    return

.check:
    invoke fill, &%$old, 0, Config_size
    invoke current_config, r13, &%$old, &%$err
    test eax, eax
    jnz .draft
    cmp qword [%$err + Buf.len], 0
    jne .bad_config
.draft:
    invoke draft_config, [file], r13, &%$new, &%$err
    test eax, eax
    jz .bad_config
    invoke check, &%$old, &%$new
    xor eax, eax
    return
.bad_config:
    die "%s", [%$err + Buf.p]

.run:
    invoke make_all, &state_dir
    invoke make_all, &versions_dir
    text &lock_path, 2 * PATH, "%s/lock", &state_dir
    text &journal_path, 2 * PATH, "%s/journal", &state_dir
    sys openat, AT_FDCWD, &lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644
    sys flock, rax, LOCK_EX | LOCK_NB
    test rax, rax
    js .running
    ; О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    invoke load_config, [file], r13, &cfg, &%$err
    test eax, eax
    jnz .configured
    mov qword [%$old], 0        ; чужая ошибка здесь не нужна
    mov qword [%$old + 8], 0
    invoke current_config, r13, &cfg, &%$old
    test eax, eax
    jz .bad_config
.configured:
    mov rax, [cfg + Config.folders]
    mov [folders], rax
    mov rax, [cfg + Config.nfolders]
    mov [nfolders], rax
    call socket_address
    sys unlinkat, AT_FDCWD, &address + UnixAddr.path, 0
    ; Клиент мог уйти, не дочитав ответ.
    invoke fill, &%$ignore, 0, 32
    mov qword [%$ignore], 1     ; SIG_IGN
    sys rt_sigaction, SIGPIPE, &%$ignore, 0, 8
    sys socket, AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0
    mov r12, rax
    sys bind, r12, &address, UnixAddr_size
    test rax, rax
    js .no_socket
    sys listen, r12, 8
    test rax, rax
    js .no_socket
    invoke str_cmp, [cfg + Config.name], [cfg + Config.peer]
    xor ecx, ecx
    test eax, eax
    setg cl
    mov [me], rcx
    sys inotify_init1, IN_NONBLOCK | IN_CLOEXEC
    mov [events], rax
    call init_scan
    call init_pull
    call init_net
    mov rbx, [nfolders]
.root:
    call add_root
    dec rbx
    jnz .root
    invoke open_journal, &journal_path
    invoke run, r12
.running:
    die "already running"
.no_socket:
    die "%s: %m", &address + UnixAddr.path, rax
endproc
