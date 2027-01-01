; Соединение с пиром: приветствие, индекс, запросы файлов.

; Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
OUT_HIGH equ 256 << 10
CHUNK equ 256 << 10
; Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
PUSH_MOST equ 256 << 10

struc Peer
    .fd resq 1
    .connected resb 1
    .incoming resb 1
    .full resb 1                ; пиру нужен весь индекс
    .has_synced resb 1
    resd 1
    ; Сколько первых в changed легло туда при соединении и последний seq на тот момент.
    .first resq 1
    .since resq 1
    .epoch resq 1
    .acked resq 1
    .synced resq 1
    .sent_seq resq 1            ; номер последнего SYNCED плюс один
endstruc

struc Serve
    .token resd 1
    .id resd 1
    .fd resq 1
    .m resb Meta_size
    .hashes resq 1              ; место хешей пира в serve_hashes и сколько их
    .count resq 1
    .off resq 1
endstruc

section .data
align 8, db 0
peer: dq -1
    times Peer_size - 8 db 0

section .bss
alignb 8
peer_map: resd 1 << 16          ; номер папки у пира → у нас, -1 — такой нет
nmap: resq 1
inb: resq 1
in_head: resq 1
in_len: resq 1
outb: resb Buf_size
out_head: resq 1
serves: resq 1
serve_head: resq 1
nserves: resq 1
serve_hashes: resb Buf_size
budget: resq 1
push_left: resq 1

section .text

init_net:
    reserve_for inb, 1 << 30
    reserve_for serves, 1 << 34
    ret

; ---- Очередь на отправку ----

; open_frame(вид) → место начатого сообщения; end_frame(место) вписывает его длину.
proc open_frame, rbx, r12
    mov r12, rdi
    mov rbx, [outb + Buf.len]
    invoke put32, &outb, 0
    invoke put8, rdi, r12
    mov rax, rbx
    return
endproc
end_frame:
    mov rax, [outb + Buf.len]
    sub rax, rdi
    sub rax, 4
    add rdi, [outb + Buf.p]
    mov [rdi], eax
    ret

; Сколько ещё не отправлено. Портит только rax.
queued:
    mov rax, [outb + Buf.len]
    sub rax, [out_head]
    ret

; Есть ли ещё что слать из индекса. Портит только rax.
index_left:
    mov rax, [changed_head]
    cmp rax, [nchanged]
    jb .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

more_to_send:
    mov rax, [serve_head]
    cmp rax, [nserves]
    jae index_left
    mov eax, 1
    ret

all_sent:
    call index_left
    xor eax, 1
    and al, [peer + Peer.has_synced]
    cmp qword [outb + Buf.len], 0
    je .done
    xor eax, eax
.done:
    ret

; send_all → 0 или ошибка
proc send_all
.next:
    mov rsi, [out_head]
    mov rdx, [outb + Buf.len]
    sub rdx, rsi
    jbe .sent
    add rsi, [outb + Buf.p]
    sys sendto, [peer + Peer.fd], rsi, rdx, MSG_NOSIGNAL, 0, 0
    cmp rax, -EAGAIN
    je .full
    test rax, rax
    js .done
    add [out_head], rax
    jmp .next
.sent:
    xor eax, eax
    mov [outb + Buf.len], rax
    mov [out_head], rax
.done:
    return
.full:
    mov rsi, [out_head]
    cmp rsi, OUT_HIGH
    jbe .ok
    sub [outb + Buf.len], rsi
    mov rdi, [outb + Buf.p]
    add rsi, rdi
    invoke copy, rdi, rsi, [outb + Buf.len]
    mov qword [out_head], 0
.ok:
    xor eax, eax
    return
endproc

; ---- Соединение ----

section .rodata
; Уровень, настройка, значение
options:
    dd IPPROTO_TCP, TCP_NODELAY, 1
    dd SOL_SOCKET, SO_KEEPALIVE, 1
    dd IPPROTO_TCP, TCP_KEEPIDLE, 60
    dd IPPROTO_TCP, TCP_KEEPINTVL, 15
    dd IPPROTO_TCP, TCP_KEEPCNT, 4
    dd IPPROTO_TCP, TCP_USER_TIMEOUT, 300000
    dd IPPROTO_TCP, TCP_NOTSENT_LOWAT, 128 << 10
    ; Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
    dd IPPROTO_TCP, TCP_RTO_MAX_MS, 2000
options_end:
protocol: db "mini-sync 2", 0
section .text

; tune(сокет)
proc tune, rbx, r12
    mov r12, rdi
    lea rbx, [options]
.next:
    sys setsockopt, r12, dword [rbx], dword [rbx + 4], &rbx + 8, 4
    add rbx, 12
    cmp rbx, options_end
    jb .next
    ; cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
    sys setsockopt, r12, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3
    return
endproc

; put_name(строка): дописывает её в outb с длиной
put_name:
    call str_len
    mov rsi, rdi
    invoke put_text, &outb, rsi, rax
    ret

proc greet, rbx, r12, r13
    mov byte [peer + Peer.connected], 1
    invoke open_frame, HELLO
    mov rbx, rax
    invoke put_name, &protocol
    invoke put_name, [cfg + Config.name]
    invoke put64, &outb, [epoch]
    invoke put64, rdi, [peer_epoch]
    invoke put64, rdi, [peer_seq]
    mov r12, [folders]
    mov r13, [nfolders]
.next:
    invoke put_name, [r12 + Folder.name]
    add r12, Folder_size
    dec r13
    jnz .next
    invoke end_frame, rbx
    return
endproc

clear_serves:
    imul rsi, [nserves], Serve_size
    invoke release, [serves]
    invoke clear, &serve_hashes
    mov qword [serve_head], 0
    mov qword [nserves], 0
    ret
clear_changed:
    mov rsi, [nchanged]
    shl rsi, 3
    invoke release, [changed]
    mov qword [changed_head], 0
    mov qword [nchanged], 0
    mov qword [peer + Peer.first], 0
    ret

; disconnect(причина, годится ли ещё принятое)
proc disconnect, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    test esi, esi
    jnz .keep
    call drop_partial
.keep:
    cmp qword [peer + Peer.fd], 0
    jl .done
    cmp byte [greeted], 0
    je .close
    invoke reason, rbx
    say "peer disconnected: %s", rax
.close:
    sys close, [peer + Peer.fd]
    mov rbx, [serve_head]
.serve:
    cmp rbx, [nserves]
    jae .served
    imul r13, rbx, Serve_size
    add r13, [serves]
    inc rbx
    cmp qword [r13 + Serve.fd], 0
    jl .serve
    sys close, [r13 + Serve.fd]
    jmp .serve
.served:
    invoke fill, &peer, 0, Peer_size
    mov qword [peer + Peer.fd], -1
    mov byte [greeted], 0
    mov qword [nmap], 0
    mov rsi, [in_head]
    add rsi, [in_len]
    invoke release, [inb]
    mov qword [in_head], 0
    mov qword [in_len], 0
    invoke clear, &outb
    mov qword [out_head], 0
    call clear_serves
    call clear_changed
    invoke reset_needs, r12
    call save
.done:
    return
endproc

; ---- Приём ----

; take_text(Cur, строка) → она ли там
proc take_text, rbx, r12
    mov rbx, rsi
    call get16
    mov r12, rax
    invoke get, rdi, r12
    invoke same_as, rbx, rax, r12
    sete al
    movzx eax, al
    return
endproc

; on_hello(Cur) → 0 или ошибка
; Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
by_turn:
    mov rax, [rdi]
    call .turn
    mov r8, rax
    mov rax, [rsi]
    call .turn
    cmp r8, rax
    seta al
    setb cl
    sub al, cl
    movsx eax, al
    ret
.turn:
    entry rcx, rax
    cmp byte [rcx + Entry.state], LIVE
    jne .by_id
    cmp byte [rcx + Entry.kind], K_DIR
    je .by_id
    cmp qword [rcx + Entry.seq], 0
    je .by_id
    mov rax, [rcx + Entry.seq]
    bts rax, 63
.by_id:
    ret

proc on_hello, rbx, r12
    mov rbx, rdi
    invoke take_text, rbx, &protocol
    test eax, eax
    jz .wrong
    invoke take_text, rbx, [cfg + Config.peer]
    test eax, eax
    jz .wrong
    invoke get64, rbx
    mov [peer + Peer.epoch], rax
    call get64
    cmp rax, [epoch]
    setne [peer + Peer.full]
    call get64
    xor ecx, ecx
    cmp byte [peer + Peer.full], 0
    cmovne rax, rcx
    mov [peer + Peer.acked], rax
.folder:
    mov rax, [rbx + Cur.p]
    cmp rax, [rbx + Cur.end]
    je .mapped
    cmp qword [nmap], 1 << 16
    jae .mapped
    invoke get16, rbx
    mov r12, rax
    invoke get, rbx, r12
    cmp byte [rbx + Cur.bad], 0
    jne .torn
    invoke same_folder, rax, r12
    mov rcx, [nmap]
    mov [peer_map + rcx * 4], eax
    inc qword [nmap]
    jmp .folder
.mapped:
    cmp byte [rbx + Cur.bad], 0
    jne .torn
    call clear_changed
    mov rdi, [nfolders]
    mov rsi, [changed]
    xor ecx, ecx
.queue:
    cmp rdi, [nents]
    jae .queued
    cmp byte [peer + Peer.full], 0
    jne .take
    entry rax, rdi
    mov rax, [rax + Entry.seq]
    cmp rax, [peer + Peer.acked]
    jbe .old
.take:
    mov [rsi + rcx * 8], rdi
    inc rcx
.old:
    inc rdi
    jmp .queue
.queued:
    mov [nchanged], rcx
    mov [peer + Peer.first], rcx
    mov rax, [last_seq]
    mov [peer + Peer.since], rax
    invoke sort, rsi, rcx, 8, &by_turn
    mov qword [peer + Peer.sent_seq], 0
    mov qword [push_left], PUSH_MOST
    mov byte [greeted], 1
    say "peer connected"
    call bloated
    test eax, eax
    jz .done
    invoke compact, [peer + Peer.acked]
.done:
    xor eax, eax
    return
.wrong:
    mov rax, E_WRONG
    return
.torn:
    mov rax, E_TORN
    return
endproc

; folder_here(номер папки у пира) → у нас или -1
folder_here:
    mov rax, -1
    cmp rdi, [nmap]
    jae .done
    movsxd rax, dword [peer_map + rdi * 4]
.done:
    ret

; read_name(Cur): папка, версии и путь файла → rax — его номер или NIL, если такого быть не может, rdx — версии
proc read_name, rbx, r12, r13, r14
    mov rbx, rdi
    call get16
    invoke folder_here, rax
    mov r12, rax
    invoke get64, rbx
    mov r13, rax
    call get16
    mov r14, rax
    invoke get, rbx, r14
    cmp byte [rbx + Cur.bad], 0
    jne .none
    test r12, r12
    js .none
    mov rbx, rax
    invoke fits, rbx, r14
    test eax, eax
    jz .none
    invoke intern_path, r12, rbx, r14
    mov rdx, r13
    return
.none:
    mov eax, NIL
    return
endproc

; on_request(Cur)
proc on_request, rbx, r12
    mov rbx, rdi
    imul r12, [nserves], Serve_size
    add r12, [serves]
    inc qword [nserves]
    call get32
    mov [r12 + Serve.token], eax
    mov qword [r12 + Serve.fd], -1
    mov qword [r12 + Serve.off], 0
    invoke read_name, rbx
    cmp eax, NIL
    je .named
    entry rdi, rax
    mov ecx, NIL
    cmp [rdi + Entry.ver], rdx
    cmovne eax, ecx
    cmp byte [rdi + Entry.kind], K_FILE
    cmovne eax, ecx
.named:
    mov [r12 + Serve.id], eax
    cmp eax, NIL
    je .hashes
    invoke meta_of, rdi, &r12 + Serve.m
.hashes:
    mov rax, [serve_hashes + Buf.len]
    mov [r12 + Serve.hashes], rax
    mov rdx, [rbx + Cur.end]
    sub rdx, [rbx + Cur.p]
    mov rax, rdx
    shr rax, 3
    mov [r12 + Serve.count], rax
    and rdx, -8
    invoke put, &serve_hashes, [rbx + Cur.p], rdx
    return
endproc

; message(вид, Cur) → 0 или ошибка
proc message, rbx, r12, r13
    local %$rec, Rec_size
    frame
    mov rbx, rsi
    mov r12, rdi
    xor eax, eax
    cmp r12d, HELLO
    sete al
    cmp al, [greeted]
    je .wrong
    cmp r12d, CONTENT
    ja .torn
    mov rdi, rbx
    jmp [.kinds + r12 * 8]

section .rodata
.kinds: dq .torn, .hello, .entries, .synced, .request, .file, .file, .content
section .text

.hello:
    call on_hello
    return

.entries:
    mov rax, [rbx + Cur.p]
    cmp rax, [rbx + Cur.end]
    je .all_entries
    invoke get_rec, rbx, &%$rec
    cmp byte [rbx + Cur.bad], 0
    jne .torn
    invoke folder_here, dword [%$rec + Rec.folder]
    test rax, rax
    js .entries
    mov rsi, rax
    invoke receive, &%$rec
    jmp .entries
.all_entries:
    mov byte [peer + Peer.has_synced], 0
    call save
    xor eax, eax
    return

.synced:
    call get64
    mov [peer + Peer.synced], rax
    mov byte [peer + Peer.has_synced], 1
    jmp .end

.request:
    call on_request
    jmp .end

.content:
    call read_name
    cmp eax, NIL
    je .end
    mov rcx, [rbx + Cur.end]
    sub rcx, [rbx + Cur.p]
    invoke on_content, rax, rdx, [rbx + Cur.p]
    jmp .end

.file:
    call get32
    mov r13, rax
    cmp r12d, DATA
    jne .file_end
    call get64
    mov rsi, rax
    call .known
    mov rcx, [rbx + Cur.end]
    sub rcx, [rbx + Cur.p]
    invoke on_data, r13, rsi, [rbx + Cur.p]
    jmp .end
.file_end:
    call .known
    call get8
    xor esi, esi
    cmp eax, 1
    sete sil
    invoke on_end, r13
.end:
    cmp byte [rbx + Cur.bad], 0
    jne .torn
    xor eax, eax
    return
; Возвращается, только если на такой номер ещё ждут ответа.
.known:
    cmp byte [rbx + Cur.bad], 0
    jne .torn
    invoke asked_place, r13
    test rax, rax
    js .torn
    mov rdi, rbx
    ret
.wrong:
    mov rax, E_WRONG
    return
.torn:
    mov rax, E_TORN
    return
endproc

; receive_all → 0 или ошибка: принимает, что пришло, но не бесконечно
proc receive_all, rbx, r12, r13, r14, r15
    local %$body, Cur_size
    local %$top                 ; сколько места в inb занимали
    frame
    xor r12d, r12d              ; r12 — сколько принято
    xor r15d, r15d              ; r15 — ответ
    mov [%$top], r12
.read:
    cmp r12, 4 << 20
    jae .done
    ; Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
    mov rsi, [in_head]
    cmp rsi, 2 * CHUNK
    jbe .receive
    mov rdi, [inb]
    add rsi, rdi
    invoke copy, rdi, rsi, [in_len]
    mov qword [in_head], 0
.receive:
    mov rsi, [inb]
    add rsi, [in_head]
    add rsi, [in_len]
    sys recvfrom, [peer + Peer.fd], rsi, CHUNK, 0, 0, 0
    cmp rax, -EAGAIN
    je .done
    test rax, rax
    js .failed
    jz .closed
    add r12, rax
    add [in_len], rax
    mov rbx, [inb]
    add rbx, [in_head]          ; rbx — начало сообщения, r14 — конец принятого
    mov r14, rbx
    add r14, [in_len]
    mov rax, r14
    sub rax, [inb]
    cmp rax, [%$top]
    jbe .next
    mov [%$top], rax
.next:
    lea r13, [rbx + 4]
    cmp r13, r14
    ja .parsed
    mov eax, [rbx]
    test eax, eax
    jz .torn
    cmp eax, 256 << 20
    ja .torn
    mov [%$body + Cur.p], r13
    add r13, rax                ; r13 — конец сообщения
    cmp r13, r14
    ja .parsed
    mov [%$body + Cur.end], r13
    mov qword [%$body + Cur.bad], 0
    invoke get8, &%$body
    mov rdx, rdi
    invoke message, rax, rdx
    test rax, rax
    js .bad
    mov rbx, r13
    jmp .next
.parsed:
    sub r14, rbx
    mov [in_len], r14
    sub rbx, [inb]
    test r14, r14
    cmovz rbx, r14
    mov [in_head], rbx
    jmp .read
.closed:
    mov rax, E_CLOSED
.failed:
    mov r15, rax
.done:
    cmp qword [in_len], 0
    jne .kept
    invoke release, [inb], [%$top]
.kept:
    mov rax, r15
.bad:
    return
.torn:
    mov rax, E_TORN
    return
endproc

; ---- Отправка ----

; feed_entry(номер) → отправлена ли запись
proc feed_entry
    entry rcx, rdi
    mov al, [rcx + Entry.state]
    cmp al, LIVE
    je .known
    cmp al, DEAD
    jne .no
.known:
    cmp byte [peer + Peer.full], 0
    jne .send
    mov rax, [rcx + Entry.seq]
    cmp rax, [peer + Peer.acked]
    jbe .no
.send:
    mov rsi, rdi
    invoke encode, &outb, rsi
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; push_file(номер): содержимое без запроса; не вышло — его запросят.
proc push_file, rbx, r12, r13, r14, r15
    local %$path, PATH
    local %$now, Meta_size
    local %$ours, Meta_size
    frame
    mov r12, rdi
    call open_entry
    test rax, rax
    js .done
    mov rbx, rax
    entry r13, r12
    mov r15, [r13 + Entry.size]
    invoke open_frame, CONTENT
    mov r14, rax
    invoke root_of, r12
    invoke put16, &outb, rax
    invoke put64, rdi, [r13 + Entry.ver]
    invoke path_of, r12, &%$path
    invoke put_text, &outb, &%$path, rax
    ; Сразу на место, лишнее копирование заметно.
    invoke room, &outb, r15
    mov rsi, rax
    invoke pread_all, rbx, rsi, r15, 0
    cmp rax, r15
    jne .changed
    ; Сверки после чтения хватает: она ловит и всё, что было до него.
    invoke stat_fd, rbx, &%$now
    test rax, rax
    jnz .cancel
    invoke meta_of, r13, &%$ours
    invoke same_meta, &%$now, &%$ours
    jne .changed
    add [outb + Buf.len], r15
    invoke end_frame, r14
    jmp .close
.changed:
    invoke mark_dirty, r12
.cancel:
    mov [outb + Buf.len], r14
.close:
    sys close, rbx
.done:
    return
endproc

; serve(Serve): шлёт очередные блоки файла → 1 — кончился, 0 — буфер полон, меньше нуля — ошибка
proc serve, rbx, r12, r13, r14, r15
    local %$m, Meta_size
    frame
    mov rbx, rdi
    cmp dword [rbx + Serve.id], NIL
    je .changed
    cmp qword [rbx + Serve.fd], 0
    jge .next
    ; Одному блоку хватит сверки после чтения.
    mov edi, [rbx + Serve.id]
    cmp qword [rbx + Serve.m + Meta.size], BLOCK
    ja .checked
    call open_entry
    jmp .opened
.checked:
    call open_same
.opened:
    test rax, rax
    js .done
    mov [rbx + Serve.fd], rax
.next:
    mov r12, [rbx + Serve.m + Meta.size]
    sub r12, [rbx + Serve.off]
    jbe .check
    mov eax, BLOCK
    cmp r12, rax
    cmova r12, rax              ; r12 — длина блока
    call queued
    cmp rax, OUT_HIGH
    jae .full
    cmp qword [budget], 0
    jle .full
    sub [budget], r12
    invoke open_frame, DATA
    mov r13, rax                ; r13 — место сообщения
    invoke put32, &outb, dword [rbx + Serve.token]
    invoke put64, rdi, [rbx + Serve.off]
    invoke room, rdi, r12
    mov r14, rax                ; r14 — место блока
    invoke pread_all, [rbx + Serve.fd], r14, r12, [rbx + Serve.off]
    cmp rax, r12
    jne .unread
    mov r15, [rbx + Serve.off]
    shr r15, 17
    add [rbx + Serve.off], r12
    cmp r15, [rbx + Serve.count]
    jae .send
    invoke xxh64, r14, r12, 0
    mov rcx, [serve_hashes + Buf.p]
    add rcx, [rbx + Serve.hashes]
    cmp rax, [rcx + r15 * 8]
    je .skip
.send:
    add [outb + Buf.len], r12
    invoke end_frame, r13
    jmp .next
.skip:
    mov [outb + Buf.len], r13
    jmp .next

.unread:
    ; Недочитанное из-за ошибки диска целым не назвать.
    mov [outb + Buf.len], r13
    jmp .dirty
.check:
    invoke stat_fd, [rbx + Serve.fd], &%$m
    test rax, rax
    jnz .dirty
    invoke same_meta, &%$m, &rbx + Serve.m
    jne .dirty
    mov eax, 1
    return
.dirty:
    invoke mark_dirty, dword [rbx + Serve.id]
.changed:
    mov rax, E_CHANGED
.done:
    return
.full:
    xor eax, eax
    return
endproc

; Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
proc feed, rbx, r12, r13, r14, r15
    local %$pushed, BATCH * 4   ; больше BATCH файлов получатель без запроса не примет
    frame
.portion:
    call queued
    cmp rax, OUT_HIGH
    jae .synced
    call index_left
    test eax, eax
    jz .synced
    xor r12d, r12d              ; r12 — сколько файлов уйдёт следом
    invoke open_frame, ENTRIES
    mov r13, rax
.entry:
    mov rax, [outb + Buf.len]
    sub rax, r13
    cmp rax, 64 << 10
    jae .entries
    call index_left
    test eax, eax
    jz .entries
    xor r14d, r14d              ; r14 — ещё идёт первый проход по полному индексу
    mov rax, [changed]
    mov rcx, [changed_head]
    mov rbx, [rax + rcx * 8]
    inc qword [changed_head]
    cmp rcx, [peer + Peer.first]
    jae .feed
    mov r14b, [peer + Peer.full]
    ; Изменённая уже после соединения стоит в очереди ещё раз, дальше.
    entry rax, rbx
    mov rax, [rax + Entry.seq]
    cmp rax, [peer + Peer.since]
    ja .entry
.feed:
    invoke feed_entry, rbx
    test eax, eax
    jz .entry
    test r14d, r14d
    jnz .entry
    entry rcx, rbx
    cmp byte [rcx + Entry.state], LIVE
    jne .entry
    cmp byte [rcx + Entry.kind], K_FILE
    jne .entry
    mov rax, [rcx + Entry.size]
    cmp rax, BLOCK
    ja .entry
    add rax, PUSH_MOST / BATCH
    cmp rax, [push_left]
    ja .entry
    sub [push_left], rax
    mov [%$pushed + r12 * 4], ebx
    inc r12
    jmp .entry
.entries:
    invoke end_frame, r13
    xor ebx, ebx
.push:
    cmp rbx, r12
    jae .portion
    invoke push_file, dword [%$pushed + rbx * 4]
    inc rbx
    jmp .push

.synced:
    call index_left
    test eax, eax
    jnz .serve
    call clear_changed
    mov rbx, [last_seq]
    lea rax, [rbx + 1]
    cmp rax, [peer + Peer.sent_seq]
    je .serve
    mov [peer + Peer.sent_seq], rax
    invoke open_frame, SYNCED
    mov r12, rax
    invoke put64, &outb, rbx
    invoke end_frame, r12
    mov qword [push_left], PUSH_MOST

.serve:
    ; Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
    mov qword [budget], 32 << 20
.next:
    mov rbx, [serve_head]
    cmp rbx, [nserves]
    jae .served
    call queued
    cmp rax, OUT_HIGH
    jae .served
    cmp qword [budget], 0
    jle .served
    imul r12, rbx, Serve_size
    add r12, [serves]
    invoke serve, r12
    test rax, rax
    jz .served
    mov r13, rax
    cmp qword [r12 + Serve.fd], 0
    jl .closed
    sys close, [r12 + Serve.fd]
.closed:
    invoke open_frame, END
    mov r14, rax
    invoke put32, &outb, dword [r12 + Serve.token]
    xor esi, esi
    test r13, r13
    setg sil
    invoke put8, rdi
    invoke end_frame, r14
    inc qword [serve_head]
    jmp .next
.served:
    mov rax, [nserves]
    test rax, rax
    jz .done
    cmp rax, [serve_head]
    jne .done
    call clear_serves
.done:
    call drop_dir
    return
endproc

rest_net:
    cmp qword [in_len], 0
    jne .out
    invoke give_back, [inb]
.out:
    cmp qword [outb + Buf.len], 0
    jne .serves
    invoke give_back, [outb + Buf.p]
.serves:
    cmp qword [nserves], 0
    jne .done
    invoke give_back, [serves]
    invoke give_back, [serve_hashes + Buf.p]
.done:
    ret
