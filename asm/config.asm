; Настройка: один файл на все машины. Копия последнего годного лежит в state_dir на случай ошибки в нём.

PORT equ 22100

struc Host
    .name resq 1
    .addr resb InetAddr_size
endstruc

section .bss
home: resq 1
state_dir: resb PATH
versions_dir: resb PATH
shown: resb PATH + 2
alignb 8
; Состояние разбора; файл разбирается один за раз.
parse_to: resq 1                ; Config
parse_err: resq 1               ; Buf, куда писать об ошибке
hosts: resq 1
nhosts: resq 1
common_rules: resb Rules_size         ; правила из [ignore]

section .text

proc init_dirs, rbx
    invoke getenv, "HOME"
    load rbx, ""
    test rax, rax
    cmovnz rbx, rax
    mov [home], rbx
    text &state_dir, PATH, "%s/.local/state/mini-sync", rbx
    text &versions_dir, PATH, "%s/.local/share/mini-sync/versions", rbx
    return
endproc

; show(имя папки) → как её писать для человека; живёт до следующего вызова
show:
    mov rdx, rdi
    load rcx, ""
    cmp byte [rdi], '/'
    je .print
    load rcx, "~"
    cmp byte [rdi], 0
    je .print
    load rcx, "~/"
.print:
    text &shown, PATH + 2, "%s%s", rcx, rdx
    lea rax, [shown]
    ret

; below(каталог, путь) → часть пути ниже каталога; 0 — он не внутри
proc below, rbx, r12
    mov rbx, rsi
    call str_len
    mov r12, rax
    test rax, rax
    jz .compare
    cmp byte [rdi + rax - 1], '/'
    jne .compare
    dec r12
.compare:
    mov rsi, rdi
    mov rdi, rbx
    call str_len
    cmp rax, r12
    jbe .no
    invoke same_bytes, rdi, rsi, r12
    jne .no
    cmp byte [rbx + r12], '/'
    jne .no
    cmp byte [rbx + r12 + 1], 0
    je .no
    lea rax, [rbx + r12 + 1]
    return
.no:
    xor eax, eax
    return
endproc

; real_copy(путь) → он же без симлинков, если такой есть
proc real_copy, rbx
    local %$real, PATH
    frame
    mov rbx, rdi
    invoke real_path, rbx, &%$real
    test eax, eax
    jz .copy
    lea rbx, [%$real]
.copy:
    invoke str_len, rbx
    invoke copy_text, rbx, rax
    return
endproc

; Пробел ли в al; ответ — ZF, портит al.
is_space:
    cmp al, ' '
    je .done
    sub al, 9
    cmp al, 13 - 9
    ja .done
    cmp al, al
.done:
    ret

; trim(начало, конец) → rax — первый непробел, rdx — длина до последнего
trim:
    cmp rdi, rsi
    jae .done
    mov al, [rdi]
    call is_space
    jne .end
    inc rdi
    jmp trim
.end:
    mov al, [rsi - 1]
    call is_space
    jne .done
    dec rsi
    jmp .end
.done:
    mov rax, rdi
    mov rdx, rsi
    sub rdx, rdi
    ret

; uncomment(начало, конец) → то же, что trim, без примечания.
; `#` начинает его в начале строки и после пробела, `\#` — просто знак.
uncomment:
    mov rcx, rdi
.next:
    cmp rcx, rsi
    jae trim
    cmp byte [rcx], '#'
    jne .step
    cmp rcx, rdi
    je .cut
    mov al, [rcx - 1]
    call is_space
    je .cut
.step:
    inc rcx
    jmp .next
.cut:
    mov rsi, rcx
    jmp trim

; add_folder(заголовок без скобок, длина) → удалось ли
proc add_folder, rbx, r12, r13, r14, r15
    local %$head
    local %$len
    local %$full, 2 * PATH
    frame
    mov [%$head], rdi
    mov [%$len], rsi
    lea rax, [rsi + 1 + 15]
    and rax, -16
    sub rsp, rax                ; путь не длиннее заголовка
    mov rbx, rsp                ; rbx — имя папки
    mov r13, [parse_to]
    mov r14, [parse_err]

    mov rdx, rsp
    add rsi, rdi
.unquote:
    cmp rdi, rsi
    jae .unquoted
    mov al, [rdi]
    inc rdi
    cmp al, '\'
    jne .keep
    cmp rdi, rsi
    jae .keep
    cmp byte [rdi], '#'
    je .unquote
.keep:
    mov [rdx], al
    inc rdx
    jmp .unquote
.unquoted:
    mov byte [rdx], 0

    cmp byte [rbx], '~'
    jne .absolute
    cmp byte [rbx + 1], 0
    je .skip_slash
    cmp byte [rbx + 1], '/'
    jne .unknown
.skip_slash:
    inc rbx
    cmp byte [rbx], '/'
    je .skip_slash
    jmp .cut
.absolute:
    cmp byte [rbx], '/'
    jne .unknown
    cmp byte [rbx + 1], 0
    je .unknown
.cut:
    invoke str_len, rbx
.cut_slash:
    test rax, rax
    jz .parts
    dec rax
    cmp byte [rbx + rax], '/'
    jne .parts
    mov byte [rbx + rax], 0
    jmp .cut_slash

.parts:
    mov r12, rbx
.part:
    invoke upto, r12, '/'
    invoke is_dots, r12, rax
    je .dots
    add r12, rax
    cmp byte [r12], 0
    je .path
    inc r12
    jmp .part

.path:
    load rcx, ""                ; начало пути и `/` после него
    mov rdx, rcx
    cmp byte [rbx], '/'
    je .join
    mov rcx, [home]
    cmp byte [rbx], 0
    je .join
    load rdx, "/"
.join:
    text &%$full, 2 * PATH, "%s%s%s", rcx, rdx, rbx
    invoke real_copy, &%$full
    mov r15, rax                ; r15 — корень
    mov r12, [r13 + Config.nfolders]
.same:
    test r12, r12
    jz .new
    dec r12
    imul rax, r12, Folder_size
    add rax, [r13 + Config.folders]
    invoke same_text, [rax + Folder.root], r15
    jne .same
    print r14, "duplicate folder %.*s", [%$len], [%$head]
    jmp .no
.new:
    mov rsi, [r13 + Config.nfolders]
    cmp rsi, 1 << 16
    je .too_many
    invoke grow, [r13 + Config.folders], rsi, Folder_size
    mov [r13 + Config.folders], rax
    imul r12, [r13 + Config.nfolders], Folder_size
    add r12, rax
    inc qword [r13 + Config.nfolders]
    invoke fill, r12, 0, Folder_size
    mov [r12 + Folder.root], r15
    invoke str_len, rbx
    invoke copy_text, rbx, rax
    mov [r12 + Folder.name], rax
    mov eax, 1
    return
.unknown:
    print r14, "unknown section: [%s]", rbx
    jmp .no
.dots:
    print r14, "folder path has . or .. in it"
.no:
    xor eax, eax
    return
.too_many:
    die "too many folders"
endproc

; decimal(строка) → rax — место за числом не длиннее пяти цифр, 0 — это не оно; rdx — число
decimal:
    xor edx, edx
    xor ecx, ecx
.next:
    movzx eax, byte [rdi + rcx]
    sub eax, '0'
    cmp eax, 9
    ja .end
    cmp ecx, 5
    je .no
    imul edx, edx, 10
    add edx, eax
    inc ecx
    jmp .next
.end:
    lea rax, [rdi + rcx]
    test ecx, ecx
    jnz .done
.no:
    xor eax, eax
.done:
    ret

; parse_addr(строка, InetAddr) → удалось ли. Порт указывают, только если он не обычный.
proc parse_addr, rbx, r12, r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d              ; r13 — номер части
.part:
    invoke decimal, rbx
    test rax, rax
    jz .no
    cmp edx, 255
    ja .no
    mov [r12 + InetAddr.ip + r13], dl
    lea rcx, [rbx + 1]
    cmp byte [rbx], '0'
    jne .no_zeros
    cmp rax, rcx
    ja .no
.no_zeros:
    mov rbx, rax
    inc r13d
    cmp r13d, 4
    je .port
    cmp byte [rbx], '.'
    jne .no
    inc rbx
    jmp .part
.port:
    mov edx, PORT
    cmp byte [rbx], ':'
    jne .end
    invoke decimal, &rbx + 1
    test rax, rax
    jz .no
    mov rbx, rax
.end:
    cmp byte [rbx], 0
    jne .no
    cmp edx, 65535
    ja .no
    xchg dl, dh                 ; по сети старший байт идёт первым
    mov [r12 + InetAddr.port], dx
    mov word [r12 + InetAddr.family], AF_INET
    mov qword [r12 + 8], 0
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; add_host(строка, длина) → удалось ли
proc add_host, rbx, r12, r13, r14
    local %$host, Host_size
    frame
    mov rbx, rdi
    lea r12, [rdi + rsi]
    mov r14, [parse_err]
    mov rdx, rsi
    invoke find, rbx, '=', rdx
    test rax, rax
    jz .no_address
    mov r13, rax
    invoke trim, rbx, r13
    invoke copy_text, rax, rdx
    mov [%$host + Host.name], rax
    invoke trim, &r13 + 1, r12
    invoke copy_text, rax, rdx
    mov r13, rax                ; r13 — адрес
    mov rbx, [hosts]
    mov r12, [nhosts]
.same:
    test r12, r12
    jz .new
    invoke same_text, [rbx + Host.name], [%$host + Host.name]
    je .duplicate
    add rbx, Host_size
    dec r12
    jmp .same
.new:
    invoke parse_addr, r13, &%$host + Host.addr
    test eax, eax
    jz .bad_address
    mov rbx, [nhosts]
    invoke grow, [hosts], rbx, Host_size
    mov [hosts], rax
    inc qword [nhosts]
    imul rdi, rbx, Host_size
    add rdi, rax
    invoke copy, rdi, &%$host, Host_size
    mov eax, 1
    return
.no_address:
    print r14, "expected: name = address"
    jmp .no
.duplicate:
    print r14, "duplicate host %s", [%$host + Host.name]
    jmp .no
.bad_address:
    print r14, "expected an IPv4 address, not %s", r13
.no:
    xor eax, eax
    return
endproc

; finish_folder(Folder) → удалось ли. Правила общие, затем свои; закрыты и другие папки внутри этой.
proc finish_folder, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r13, [parse_to]
    mov r12, [rbx + Folder.rules + Rules.pats]
    mov r14, [rbx + Folder.rules + Rules.n]
    test r14, r14
    jz .merge
    cmp byte [r12 + Pat.open], 0
    je .merge
    ; Скорее всего, хотели «только это», а синхронизировалось бы всё.
    invoke gate, &common_rules, [r12 + Pat.text], [r12 + Pat.len], 1
    cmp eax, OPEN
    je .useless
.merge:
    mov rdi, [common_rules + Rules.n]
    add rdi, r14
    mov [rbx + Folder.rules + Rules.n], rdi
    imul rdi, rdi, Pat_size
    call alloc
    mov [rbx + Folder.rules + Rules.pats], rax
    imul rdx, [common_rules + Rules.n], Pat_size
    invoke copy, rax, [common_rules + Rules.pats], rdx
    imul rdx, r14, Pat_size
    invoke copy, rdi, r12, rdx

    mov r12, [r13 + Config.nfolders]
    lea rdi, [r12 * 8 + 16]
    call alloc
    mov [rbx + Folder.rules + Rules.apart], rax
    mov r14, rax                ; r14 — куда записать следующий путь
    mov r15, [r13 + Config.folders]
.folder:
    test r12, r12
    jz .own
    invoke .close, [r15 + Folder.root]
    add r15, Folder_size
    dec r12
    jmp .folder
.own:
    invoke real_copy, &state_dir
    invoke .close, rax
    invoke real_copy, &versions_dir
    invoke .close, rax
    sub r14, [rbx + Folder.rules + Rules.apart]
    shr r14, 3
    mov [rbx + Folder.rules + Rules.napart], r14
    mov eax, 1
    return
.useless:
    invoke show, [rbx + Folder.name]
    mov r15, rax
    print [parse_err], "[%s]: %s is synced anyway; to sync only what is named, start with !/*", r15, [r12 + Pat.text]
    xor eax, eax
    return

.close:
    mov rsi, rdi
    invoke below, [rbx + Folder.root], rsi
    test rax, rax
    jz .outside
    mov [r14], rax
    add r14, 8
.outside:
    ret
endproc

S_NONE equ 0
S_HOSTS equ 1
S_IGNORE equ 2
S_FOLDER equ 3

; parse(имя файла, Buf с текстом, имя этой машины, Config, Buf для ошибки) → удалось ли
proc parse, rbx, r12, r13, r14, r15
    local %$file
    local %$me
    local %$end                 ; конец текста
    local %$mark                ; длина ошибок до этой строки
    local %$number              ; номер строки
    local %$section
    frame
    mov [%$file], rdi
    mov [%$me], rdx
    mov [parse_to], rcx
    mov [parse_err], r8
    mov r13, rcx
    mov r14, r8
    mov rbx, [rsi + Buf.p]      ; rbx — место в тексте
    mov rax, [rsi + Buf.len]
    lea rcx, [rbx + rax]
    mov [%$end], rcx
    push rax
    invoke fill, r13, 0, Config_size
    invoke fill, &common_rules, 0, Rules_size
    pop rsi
    xor eax, eax
    mov [hosts], rax
    mov [nhosts], rax
    mov [%$number], rax
    mov [%$section], rax
    invoke xxh64, rbx, rsi, 0
    mov [r13 + Config.hash], rax

.line:
    mov rdx, [%$end]
    sub rdx, rbx
    jbe .machines
    invoke find, rbx, 10, rdx
    test rax, rax
    cmovz rax, [%$end]
    mov rdi, rbx
    lea rbx, [rax + 1]
    inc qword [%$number]
    invoke uncomment, rdi, rax
    test rdx, rdx
    jz .line
    mov r12, rax                ; r12 и r15 — сама строка и её длина
    mov r15, rdx
    mov rax, [r14 + Buf.len]
    mov [%$mark], rax
    print r14, "%s:%u: ", [%$file], [%$number]
    cmp r15, 1
    je .content
    cmp byte [r12], '['
    jne .content
    cmp byte [r12 + r15 - 1], ']'
    jne .content

    inc r12
    sub r15, 2
    mov qword [%$section], S_HOSTS
    invoke same_as, "hosts", r12, r15
    je .good
    mov qword [%$section], S_IGNORE
    invoke same_as, "ignore", r12, r15
    je .good
    mov qword [%$section], S_FOLDER
    invoke add_folder, r12, r15
    jmp .checked

.content:
    mov rax, [%$section]
    cmp eax, S_HOSTS
    jb .homeless
    je .host
    lea rcx, [common_rules]
    cmp eax, S_IGNORE
    je .rule
    imul rcx, [r13 + Config.nfolders], Folder_size
    add rcx, [r13 + Config.folders]
    sub rcx, Folder_size - Folder.rules
.rule:
    push rcx
    invoke grow, [rcx + Rules.pats], [rcx + Rules.n], Pat_size
    pop rcx
    mov [rcx + Rules.pats], rax
    imul rdx, [rcx + Rules.n], Pat_size
    add rdx, rax
    inc qword [rcx + Rules.n]
    push rdx
    invoke parse_pat, r12, r15, rdx
    pop rdx
    test eax, eax
    jz .unsupported
    cmp qword [%$section], S_IGNORE
    jne .good
    cmp byte [rdx + Pat.open], 0
    mov byte [rdx + Pat.open], 0
    jne .good
    print r14, "[ignore] lines go without !"
    jmp .no
.host:
    invoke add_host, r12, r15
.checked:
    test eax, eax
    jz .no
.good:
    mov rax, [%$mark]
    mov [r14 + Buf.len], rax
    jmp .line

.unsupported:
    print r14, "unsupported rule: %.*s", r15, r12
    jmp .no
.homeless:
    print r14, "line before the first section"
.no:
    xor eax, eax
    return

.machines:
    mov rax, [r14 + Buf.len]
    mov [%$mark], rax
    print r14, "%s: ", [%$file]
    mov rbx, [hosts]
    mov r12, [nhosts]
.machine:
    test r12, r12
    jz .stranger
    invoke same_text, [rbx + Host.name], [%$me]
    je .known
    add rbx, Host_size
    dec r12
    jmp .machine
.known:
    cmp qword [nhosts], 2
    jne .not_two
    ; Имя и адрес лежат в Config так же, как в Host.
    invoke copy, &r13 + Config.name, rbx, Host_size
    mov rax, [hosts]
    lea rsi, [rax + Host_size]
    cmp rbx, rax
    cmovne rsi, rax
    invoke copy, &r13 + Config.peer, rsi, Host_size
    mov rbx, [r13 + Config.folders]
    mov r12, [r13 + Config.nfolders]
    test r12, r12
    jz .empty
.finish:
    invoke finish_folder, rbx
    test eax, eax
    jz .no
    add rbx, Folder_size
    dec r12
    jnz .finish
    mov rax, [%$mark]
    mov [r14 + Buf.len], rax
    mov eax, 1
    return
.stranger:
    print r14, "this machine, %s, is not in [hosts]", [%$me]
    jmp .no
.not_two:
    print r14, "[hosts] should have exactly two machines for now"
    jmp .no
.empty:
    print r14, "no folders"
    jmp .no
endproc

; read_config(файл, имя этой машины, Config, Buf для ошибки, Buf для текста) → удалось ли
proc read_config, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    invoke read_file, rbx, r15
    test rax, rax
    js .unread
    invoke parse, rbx, r15, r12, r13, r14
    return
.unread:
    print r14, "%s: %m", rbx, rax
    xor eax, eax
    return
endproc

; draft_config(файл, имя этой машины, Config, Buf для ошибки) → годится ли; без последствий для работающей программы
proc draft_config, rbx
    local %$text, Buf_size
    frame
    mov qword [%$text + Buf.p], 0
    mov qword [%$text + Buf.len], 0
    lea r8, [%$text]
    call read_config
    mov ebx, eax
    invoke free_buf, &%$text
    mov eax, ebx
    return
endproc

; current_config(имя этой машины, Config, Buf для ошибки): последняя годная настройка;
; 0 с пустой ошибкой, если ещё не было ни одной.
proc current_config, rbx, r12, r13
    local %$path, PATH + 16
    local %$st, Stat_size
    frame
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    text &%$path, PATH + 16, "%s/config", &state_dir
    sys newfstatat, AT_FDCWD, &%$path, &%$st, 0
    test rax, rax
    js .none
    invoke draft_config, &%$path, rbx, r12, r13
    return
.none:
    xor eax, eax
    return
endproc

; load_config(файл, имя этой машины, Config, Buf для ошибки) → годится ли; годную запоминает
proc load_config, rbx, r12, r13
    local %$text, Buf_size
    local %$path, PATH + 16
    local %$new, PATH + 16
    frame
    mov r12, rcx
    mov qword [%$text + Buf.p], 0
    mov qword [%$text + Buf.len], 0
    lea r8, [%$text]
    call read_config
    mov ebx, eax                ; rbx — ответ
    test eax, eax
    jz .free
    text &%$path, PATH + 16, "%s/config", &state_dir
    text &%$new, PATH + 16, "%s/config.new", &state_dir
    sys openat, AT_FDCWD, &%$new, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644
    mov r13, rax
    test rax, rax
    js .failed
    invoke write_all, r13, [%$text + Buf.p], [%$text + Buf.len]
    test rax, rax
    js .close
    sys fsync, r13
    test rax, rax
    js .close
    sys renameat2, AT_FDCWD, &%$new, AT_FDCWD, &%$path, 0
.close:
    mov rdi, r13
    mov r13, rax
    sys close
    mov rax, r13
    test rax, rax
    jns .free
.failed:
    print r12, "%s: %m", &%$path, rax
    xor ebx, ebx
.free:
    invoke free_buf, &%$text
    mov eax, ebx
    return
endproc
