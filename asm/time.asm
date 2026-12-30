; Местное время: правила пояса из файла TZif или из строки POSIX.

DAY equ 86400

; month 0 — day считается от начала года с нуля, -1 — с единицы и без 29 февраля.
struc Rule
    .month resq 1
    .week resq 1
    .day resq 1
    .time resq 1
endstruc
struc Zone
    .off resq 1
    .dst_off resq 1
    .dst resq 1
    .on resb Rule_size
    .back resb Rule_size
endstruc

section .text

; rax = значение / число, без знака; портит rcx и rdx.
%macro over 2
    load rax, %1
    xor edx, edx
    mov ecx, %2
    div rcx
%endmacro

; days(год, месяц, день) → день от 1970 года. Месяц 13 — январь следующего года.
; Год считается с марта, тогда 29 февраля в нём последнее.
proc days, rbx
    mov rbx, rdx
    cmp rsi, 2
    ja .shifted
    dec rdi
    add rsi, 12
.shifted:
    imul r8, rsi, 153
    sub r8, 3 * 153 - 2
    over r8, 5
    lea rbx, [rbx + rax - 1]    ; день в году
    mov rax, rdi
    mov ecx, 400
    call floor_div
    imul r8, rax, 146097
    add rbx, r8
    imul rax, rdx, 365
    add rbx, rax
    mov r9, rdx                 ; год в четырёхсотлетии
    over r9, 4
    add rbx, rax
    over r9, 100
    sub rbx, rax
    lea rax, [rbx - 719468]
    return
endproc

; date(день) → rax — год, rcx — месяц, rdx — день
proc date, rbx
    lea rax, [rdi + 719468]
    mov ecx, 146097
    call floor_div
    imul rbx, rax, 400
    mov r8, rdx                 ; день в четырёхсотлетии, затем в году
    mov r9, rdx
    over r8, 1460
    sub r9, rax
    over r8, 36524
    add r9, rax
    over r8, 146096
    sub r9, rax
    over r9, 365
    mov r9, rax                 ; год в четырёхсотлетии
    add rbx, rax
    imul rax, rax, 365
    sub r8, rax
    over r9, 4
    sub r8, rax
    over r9, 100
    add r8, rax
    lea r10, [r8 + r8 * 4 + 2]
    over r10, 153
    mov r10, rax                ; месяц от марта
    imul r11, rax, 153
    add r11, 2
    over r11, 5
    sub r8, rax
    lea rdx, [r8 + 1]
    lea rcx, [r10 + 3]
    cmp rcx, 12
    jbe .done
    sub rcx, 12
    inc rbx
.done:
    mov rax, rbx
    return
endproc

; ---- Строка POSIX; место в ней — в rbx, разбор его сдвигает ----

; → rax — число, 0, если его нет; портит ещё rcx
number:
    xor eax, eax
.next:
    movzx ecx, byte [rbx]
    sub ecx, '0'
    cmp ecx, 9
    ja .done
    imul eax, eax, 10
    add eax, ecx
    mov ecx, 9999
    cmp eax, ecx
    cmova eax, ecx
    inc rbx
    jmp .next
.done:
    ret

; Пропускает знак al, если он здесь; ZF — был ли.
eat_al:
    cmp [rbx], al
    jne .done
    inc rbx
    cmp al, al
.done:
    ret
%macro eat 1
    mov al, %1
    call eat_al
%endmacro

; [+-]ч[:мм[:сс]] → rax — секунды
proc hours, r12, r13
    mov r13d, 1
    eat '-'
    jne .plus
    neg r13
.plus:
    eat '+'
    call number
    imul r12, rax, 3600
    eat ':'
    jne .done
    call number
    imul rax, rax, 60
    add r12, rax
    eat ':'
    jne .done
    call number
    add r12, rax
.done:
    imul r12, r13
    mov rax, r12
    return
endproc

; Имя пояса → годится ли оно
proc skip_name, r12
    mov r12, rbx
    cmp byte [rbx], '<'
    jne .letter
    invoke upto, rbx, '>'
    add rbx, rax
    eat '>'
    jmp .done
.letter:
    mov al, [rbx]
    or al, 0x20
    sub al, 'a'
    cmp al, 'z' - 'a'
    ja .done
    inc rbx
    jmp .letter
.done:
    sub r12, rbx
    xor eax, eax
    cmp r12, -3
    setle al
    return
endproc

; parse_rule(Rule) → удалось ли
proc parse_rule, r12
    mov r12, rdi
    xor eax, eax
    mov [r12 + Rule.month], rax
    mov [r12 + Rule.week], rax
    mov qword [r12 + Rule.time], 7200
    eat ','
    jne .no
    eat 'M'
    jne .day
    call number
    mov [r12 + Rule.month], rax
    dec rax
    cmp rax, 11
    ja .no
    eat '.'
    jne .no
    call number
    mov [r12 + Rule.week], rax
    dec rax
    cmp rax, 4
    ja .no
    eat '.'
    jne .no
    call number
    mov [r12 + Rule.day], rax
    cmp rax, 6
    ja .no
    jmp .time
.day:
    eat 'J'
    jne .count
    mov qword [r12 + Rule.month], -1
.count:
    call number
    mov [r12 + Rule.day], rax
.time:
    eat '/'
    jne .yes
    call hours
    mov [r12 + Rule.time], rax
.yes:
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; parse_zone(строка, Zone) → удалось ли. Смещения в строке — к западу, у нас — к востоку.
proc parse_zone, rbx, r12
    mov rbx, rdi
    mov r12, rsi
    invoke fill, r12, 0, Zone_size
    call skip_name
    test eax, eax
    jz .no
    cmp byte [rbx], 0
    je .no
    call hours
    neg rax
    mov [r12 + Zone.off], rax
    cmp byte [rbx], 0
    je .yes
    call skip_name
    test eax, eax
    jz .no
    mov byte [r12 + Zone.dst], 1
    mov rax, [r12 + Zone.off]
    add rax, 3600
    cmp byte [rbx], 0
    je .default
    cmp byte [rbx], ','
    je .rules
    call hours
    neg rax
    cmp byte [rbx], 0
    jne .rules
.default:
    load rbx, ",M3.2.0,M11.1.0"
.rules:
    mov [r12 + Zone.dst_off], rax
    invoke parse_rule, &r12 + Zone.on
    test eax, eax
    jz .no
    invoke parse_rule, &r12 + Zone.back
    return
.yes:
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; ---- Смещения ----

; rule_time(Rule, год) → миг, на который правило указывает в этом году, без учёта смещения
proc rule_time, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    cmp qword [rbx + Rule.month], 0
    jg .month
    invoke days, r12, 1, 1
    mov r13, rax
    add r13, [rbx + Rule.day]
    cmp qword [rbx + Rule.month], 0
    je .time
    ; День 60 — всегда 1 марта, поэтому в високосном году он на месте.
    cmp qword [rbx + Rule.day], 60
    jb .from_one
    test r12b, 3
    jnz .from_one
    mov rax, r12
    mov ecx, 100
    call floor_div
    test rdx, rdx
    jnz .time
    test al, 3                  ; век делится на четыре — год на 400
    jz .time
.from_one:
    dec r13
    jmp .time
.month:
    invoke days, r12, [rbx + Rule.month], 1
    mov r13, rax
    mov rsi, [rbx + Rule.month]
    invoke days, r12, &rsi + 1, 1
    mov r14, rax                ; начало следующего месяца
    ; 1 января 1970 — четверг.
    lea rax, [r13 + 4]
    mov ecx, 7
    call floor_div
    mov rax, [rbx + Rule.day]
    sub rax, rdx
    call floor_div
    add r13, rdx
    mov rax, [rbx + Rule.week]
    imul rax, rax, 7
    lea r13, [r13 + rax - 7]
.last:
    cmp r13, r14
    jl .time
    sub r13, 7
    jmp .last
.time:
    imul rax, r13, DAY
    add rax, [rbx + Rule.time]
    return
endproc

; zone_offset(Zone, время) → смещение
proc zone_offset, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    mov rax, [rbx + Zone.off]
    cmp byte [rbx + Zone.dst], 0
    je .done
    add rax, r12
    mov ecx, DAY
    call floor_div
    invoke date, rax
    mov r13, rax
    invoke rule_time, &rbx + Zone.on, r13
    sub rax, [rbx + Zone.off]
    mov r14, rax                ; когда начинается лето
    invoke rule_time, &rbx + Zone.back, r13
    sub rax, [rbx + Zone.dst_off]
    cmp r12, r14
    setge cl
    cmp r12, rax
    setl dl
    cmp r14, rax
    jl .same_year
    or cl, dl
    jmp .choose
.same_year:
    and cl, dl
.choose:
    test cl, cl
    mov rax, [rbx + Zone.off]
    cmovnz rax, [rbx + Zone.dst_off]
.done:
    return
endproc

; file_offset(Buf с файлом TZif, время) → eax — нашлось ли, rdx — смещение
proc file_offset, rbx, r12, r13, r14, r15
    local %$c, Cur_size
    local %$zone, Zone_size
    local %$rest, 128
    local %$version
    local %$flags
    local %$leaps
    local %$chars
    local %$at
    local %$kinds
    local %$types
    frame
    mov rbx, rsi
    mov rax, [rdi + Buf.p]
    mov rcx, [rdi + Buf.len]
    mov [%$c + Cur.p], rax
    lea rdx, [rax + rcx]
    mov [%$c + Cur.end], rdx
    mov byte [%$c + Cur.bad], 0
    cmp rcx, 44
    jb .no
    cmp dword [rax], 'TZif'
    jne .no
    mov r12d, 4                 ; r12 — сколько байт занимает время
.header:
    mov rax, [%$c + Cur.p]
    mov al, [rax + 4]
    mov [%$version], al
    invoke get, &%$c, 20
    call .count
    mov [%$flags], rax
    call .count
    add [%$flags], rax
    call .count
    mov [%$leaps], rax
    call .count
    mov r13, rax                ; r13 — сколько переходов
    call .count
    mov r14, rax                ; r14 — сколько видов времени
    call .count
    mov [%$chars], rax
    cmp r12, 8
    je .tables
    cmp byte [%$version], '2'
    jb .tables
    ; Дальше то же самое с временем в восемь байт.
    imul rsi, r13, 5
    call .skip_rest
    cmp byte [%$c + Cur.bad], 0
    jne .no
    mov rax, [%$c + Cur.end]
    sub rax, [%$c + Cur.p]
    cmp rax, 44
    jb .no
    mov r12d, 8
    jmp .header

.count:
    invoke get32, &%$c
    bswap eax
    ret
; Пропускает rsi байт и всё, что идёт за номерами видов.
.skip_rest:
    imul rax, r14, 6
    add rsi, rax
.skip_tail:
    add rsi, [%$chars]
    add rsi, [%$flags]
    lea rax, [r12 + 4]
    imul rax, [%$leaps]
    add rsi, rax
    invoke get, &%$c
    ret

.tables:
    mov rsi, r13
    imul rsi, r12
    invoke get, &%$c
    mov [%$at], rax
    invoke get, &%$c, r13
    mov [%$kinds], rax
    imul rsi, r14, 6
    invoke get, &%$c
    mov [%$types], rax
    xor esi, esi
    call .skip_tail
    cmp byte [%$c + Cur.bad], 0
    jne .no
    test r14, r14
    jz .no
    mov r15, r13                ; r15 — сколько переходов уже было
.search:
    test r15, r15
    jz .found
    mov rcx, [%$at]
    cmp r12, 8
    je .wide
    mov eax, [rcx + r15 * 4 - 4]
    bswap eax
    cdqe
    jmp .compare
.wide:
    mov rax, [rcx + r15 * 8 - 8]
    bswap rax
.compare:
    cmp rax, rbx
    jle .found
    dec r15
    jmp .search

.found:
    ; После последнего перехода действует строка в конце файла.
    cmp r15, r13
    jne .by_kind
    cmp r12, 8
    jne .by_kind
    mov rsi, [%$c + Cur.p]
    mov rdx, [%$c + Cur.end]
    sub rdx, rsi
    sub rdx, 2
    jle .by_kind
    cmp rdx, 128
    jae .by_kind
    mov byte [%$rest + rdx], 0
    inc rsi
    invoke copy, &%$rest
    invoke parse_zone, &%$rest, &%$zone
    test eax, eax
    jz .by_kind
    invoke zone_offset, &%$zone, rbx
    mov rdx, rax
    mov eax, 1
    return
.by_kind:
    xor eax, eax
    test r15, r15
    jz .kind
    mov rcx, [%$kinds]
    movzx eax, byte [rcx + r15 - 1]
.kind:
    cmp rax, r14
    jae .no
    imul rax, rax, 6
    add rax, [%$types]
    mov edx, [rax]
    bswap edx
    movsxd rdx, edx
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; local_offset(время) → смещение. Файл читается каждый раз: ноутбук мог переехать в другой пояс.
proc local_offset, rbx, r12, r13
    local %$path, PATH
    local %$data, Buf_size
    local %$zone, Zone_size
    frame
    mov rbx, rdi
    xor r13d, r13d              ; r13 — ответ
    invoke fill, &%$data, 0, Buf_size
    invoke getenv, "TZ"
    mov r12, rax
    load rdx, "/etc/localtime"
    load rcx, ""
    test r12, r12
    jz .file
    cmp byte [r12], ':'
    jne .named
    inc r12
.named:
    mov rdx, r12
    cmp byte [r12], 0
    je .done
    cmp byte [r12], '/'
    je .file
    load rcx, "/usr/share/zoneinfo/"
.file:
    text &%$path, PATH, "%s%s", rcx, rdx
    invoke read_file, &%$path, &%$data
    test rax, rax
    js .string
    invoke file_offset, &%$data, rbx
    mov r13, rdx
    test eax, eax
    jnz .free
.string:
    xor r13d, r13d
    test r12, r12
    jz .free
    invoke parse_zone, r12, &%$zone
    test eax, eax
    jz .free
    invoke zone_offset, &%$zone, rbx
    mov r13, rax
.free:
    invoke free_buf, &%$data
.done:
    mov rax, r13
    return
endproc

; put_stamp(куда — 16 байт, время): ГГГГММДД-ЧЧММСС
proc put_stamp, rbx, r12, r13, r14
    mov rbx, rdi
    mov r12, rsi
    invoke local_offset, r12
    add rax, r12
    mov ecx, DAY
    call floor_div
    mov rdi, rax
    over rdx, 60
    mov r14, rdx                ; секунды
    over rax, 60
    mov r13, rdx                ; минуты
    mov r12, rax                ; часы
    call date
    text rbx, 16, "%04d%02d%02d-%02d%02d%02d", rax, rcx, rdx, r12, r13, r14
    return
endproc

; parse_stamp(строка) → время или -1
proc parse_stamp, rbx, r12, r13
    local %$parts, 6 * 8        ; год, месяц, день, часы, минуты, секунды
    frame
    mov rsi, rdi
    xor ecx, ecx
.part:
    cmp ecx, 3
    jne .digits
    cmp byte [rsi], '-'
    jne .no
    inc rsi
.digits:
    mov edx, 2
    mov eax, 4
    test ecx, ecx
    cmovz edx, eax
    xor eax, eax
.digit:
    movzx edi, byte [rsi]
    sub edi, '0'
    cmp edi, 9
    ja .no
    imul eax, eax, 10
    add eax, edi
    inc rsi
    dec edx
    jnz .digit
    mov [%$parts + rcx * 8], rax
    inc ecx
    cmp ecx, 6
    jb .part
    mov rsi, [%$parts + 8]
    lea rax, [rsi - 1]
    cmp rax, 11
    ja .no
    mov rdx, [%$parts + 16]
    lea rax, [rdx - 1]
    cmp rax, 30
    ja .no
    cmp qword [%$parts + 24], 23
    ja .no
    cmp qword [%$parts + 32], 59
    ja .no
    cmp qword [%$parts + 40], 60
    ja .no
    invoke days, [%$parts]
    imul rbx, rax, DAY
    imul rax, [%$parts + 24], 3600
    add rbx, rax
    imul rax, [%$parts + 32], 60
    add rbx, rax
    add rbx, [%$parts + 40]     ; rbx — местное время
    invoke local_offset, rbx
    mov rdi, rbx
    sub rdi, rax
    call local_offset
    sub rbx, rax
    mov rax, rbx
    return
.no:
    mov rax, -1
    return
endproc
