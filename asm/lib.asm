; То немногое, что обычно берут из libc: байты, строки, образцы текста, каталоги.

section .rodata
%include "errors.inc"

section .text

; ---- Байты и строки ----

; copy(куда, откуда, сколько): вперёд, поэтому годится и для сдвига к началу. rdi — конец записанного.
copy:
    mov rcx, rdx
    rep movsb
    ret

; fill(куда, чем, сколько)
fill:
    mov eax, esi
    mov rcx, rdx
    rep stosb
    ret

; same_bytes(a, b, сколько). Не портит rcx и r8–r11.
same_bytes:
    cmp rdx, 16
    jb .short
.next:
    movdqu xmm6, [rdi]
    movdqu xmm7, [rsi]
    pcmpeqb xmm6, xmm7
    pmovmskb eax, xmm6
    cmp eax, 0xffff
    jne .done
    add rdi, 16
    add rsi, 16
    sub rdx, 16
    jz .done
    cmp rdx, 16
    jae .next
    ; Остаток — вместе с уже сверенным.
    movdqu xmm6, [rdi + rdx - 16]
    movdqu xmm7, [rsi + rdx - 16]
    pcmpeqb xmm6, xmm7
    pmovmskb eax, xmm6
    cmp eax, 0xffff
    ret
.short:
    cmp edx, 8
    jb .half
    mov rax, [rdi]
    cmp rax, [rsi]
    jne .done
    mov rax, [rdi + rdx - 8]
    cmp rax, [rsi + rdx - 8]
    ret
.half:
    cmp edx, 4
    jb .bytes
    mov eax, [rdi]
    cmp eax, [rsi]
    jne .done
    mov eax, [rdi + rdx - 4]
    cmp eax, [rsi + rdx - 4]
    ret
.bytes:
    test edx, edx
    jz .done
    mov al, [rdi]
    cmp al, [rsi]
    jne .done
    mov al, [rdi + rdx - 1]
    cmp al, [rsi + rdx - 1]
    jne .done
    shr edx, 1
    mov al, [rdi + rdx]
    cmp al, [rsi + rdx]
.done:
    ret

; Портит только rax.
str_len:
    xor eax, eax
.next:
    cmp byte [rdi + rax], 0
    je .done
    inc rax
    jmp .next
.done:
    ret

; Меньше, ноль или больше нуля в eax. Портит только eax и rcx.
str_cmp:
    xor ecx, ecx
.next:
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .done
    cmp al, [rsi + rcx]
    jne .done
    inc rcx
    jmp .next
.done:
    movzx ecx, byte [rsi + rcx]
    sub eax, ecx
    ret

; same_text(a, b); портит только eax и rcx.
same_text:
    call str_cmp
    test eax, eax
    ret

; same_as(строка, байты, сколько): строка с нулём на конце против байтов с длиной.
same_as:
    call str_len
    cmp rax, rdx
    je same_bytes
    ret

; find(где, знак, сколько) → место или 0
find:
    add rdx, rdi
.next:
    cmp rdi, rdx
    jae .none
    cmp [rdi], sil
    je .hit
    inc rdi
    jmp .next
.hit:
    mov rax, rdi
    ret
.none:
    xor eax, eax
    ret

; find_last(где, знак, сколько) → место или 0
find_last:
    lea rax, [rdi + rdx]
.next:
    cmp rax, rdi
    jbe .none
    dec rax
    cmp [rax], sil
    jne .next
    ret
.none:
    xor eax, eax
    ret

; upto(строка, знак) → сколько байт до него или до конца. Портит только rax.
upto:
    xor eax, eax
.next:
    cmp byte [rdi + rax], 0
    je .done
    cmp [rdi + rax], sil
    je .done
    inc rax
    jmp .next
.done:
    ret

; has(где, сколько, непустая строка) → есть ли она там
proc has, rbx, r12, r13, r14
    mov rbx, rdi
    mov r13, rdx
    invoke str_len, rdx
    mov r14, rax
    lea r12, [rsi + 1]
    sub r12, rax                ; r12 — сколько мест осталось проверить
    jle .no
    ; По 16 мест сразу: где совпали и первый знак, и последний, проверяется целиком.
    movzx eax, byte [r13]
    imul eax, eax, 0x01010101
    movd xmm0, eax
    pshufd xmm0, xmm0, 0
    movzx eax, byte [r13 + r14 - 1]
    imul eax, eax, 0x01010101
    movd xmm1, eax
    pshufd xmm1, xmm1, 0
.next:
    cmp r12, 16
    jae .read
    ; За концом читать можно, только пока не кончилась страница.
    lea eax, [rbx + r14 - 1]
    and eax, PAGE - 1
    cmp eax, PAGE - 16
    ja .place
.read:
    movdqu xmm2, [rbx]
    movdqu xmm3, [rbx + r14 - 1]
    pcmpeqb xmm2, xmm0
    pcmpeqb xmm3, xmm1
    pand xmm2, xmm3
    pmovmskb r8d, xmm2
    cmp r12, 16
    jae .hits
    mov ecx, r12d
    mov eax, -1
    shl eax, cl
    not eax
    and r8d, eax
.hits:
    test r8d, r8d
    jz .step
    bsf ecx, r8d
    lea eax, [r8 - 1]
    and r8d, eax
    invoke same_bytes, &rbx + rcx, r13, r14
    jne .hits
.yes:
    mov eax, 1
    return
.step:
    add rbx, 16
    sub r12, 16
    jg .next
.no:
    xor eax, eax
    return
.place:
    invoke same_bytes, rbx, r13, r14
    je .yes
    inc rbx
    dec r12
    jnz .place
    jmp .no
endproc

; is_dot(имя): `.` или `..`
is_dot:
    cmp byte [rdi], '.'
    jne .done
    cmp byte [rdi + 1], 0
    je .done
    cmp byte [rdi + 1], '.'
    jne .done
    cmp byte [rdi + 2], 0
.done:
    ret

; is_dots(часть пути, длина): то же, но без нуля на конце. Портит только флаги.
is_dots:
    cmp byte [rdi], '.'
    jne .done
    cmp rsi, 1
    je .done
    cmp rsi, 2
    jne .done
    cmp byte [rdi + 1], '.'
.done:
    ret

; error_text(номер) → строка. Портит только rax и rdi.
error_text:
    lea rax, [errors]
.next:
    cmp rax, errors_end
    jae .unknown
    test edi, edi
    jz .found
    dec edi
.skip:
    inc rax
    cmp byte [rax - 1], 0
    jne .skip
    jmp .next
.found:
    cmp byte [rax], 0
    je .unknown
    ret
.unknown:
    load rax, "Unknown error"
    ret

; ---- Текст ----

; format(куда, размер, образец, аргументы) → сколько вышло бы без ограничения.
; Понимает %s, %.*s (сначала длина), %c, %d, %u, %m (ответ ядра или своя причина) и ширину с `-` или `0`.
; Каждый аргумент — 8 байт.
proc format, rbx, r12, r13, r14, r15
    local %$digits, 24
    frame
    mov r8, rcx
    xor ebx, ebx                ; rbx — сколько вышло
.next:
    mov al, [rdx]
    inc rdx
    test al, al
    jz .end
    cmp al, '%'
    je .spec
    call .out
    jmp .next

.spec:
    xor r9d, r9d                ; прижать ли влево
    mov r10d, ' '               ; чем дополнять
    xor r11d, r11d              ; ширина
    mov r13, -1                 ; длиннее не печатать
    mov al, [rdx]
    cmp al, '-'
    jne .not_left
    inc r9d
    inc rdx
.not_left:
    cmp al, '0'
    jne .width
    mov r10d, '0'
    inc rdx
.width:
    movzx eax, byte [rdx]
    sub eax, '0'
    cmp eax, 9
    ja .most
    imul r11, r11, 10
    add r11, rax
    inc rdx
    jmp .width
.most:
    mov al, [rdx]
    cmp al, '.'
    jne .kind
    mov r13, [r8]
    add r8, 8
    add rdx, 2
    mov al, [rdx]
.kind:
    inc rdx
    mov r14, [r8]
    add r8, 8
    cmp al, 's'
    je .string
    cmp al, 'm'
    je .reason
    cmp al, 'c'
    je .char

    xor r15d, r15d              ; есть ли минус
    cmp al, 'd'
    jne .number
    test r14, r14
    jns .number
    neg r14
    inc r15d
.number:
    lea r12, [%$digits + 24]
    mov rcx, rdx
    mov rax, r14
    mov r14d, 10
.digit:
    xor edx, edx
    div r14
    add dl, '0'
    dec r12
    mov [r12], dl
    test rax, rax
    jnz .digit
    mov rdx, rcx
    test r15d, r15d
    jz .measured
    dec r12
    mov byte [r12], '-'
.measured:
    lea r14, [%$digits + 24]
    sub r14, r12
    jmp .field

.char:
    lea r12, [%$digits]
    mov [r12], r14b
    mov r14d, 1
    jmp .field
.reason:
    push rdi
    invoke reason, r14
    pop rdi
    mov r14, rax
.string:
    mov r12, r14
    xor r14d, r14d
.measure:
    cmp r14, r13
    jae .field
    cmp byte [r12 + r14], 0
    je .field
    inc r14
    jmp .measure

; r12 и r14 — что напечатать и какой длины.
.field:
    mov r15, r11
    sub r15, r14
    test r9d, r9d
    jnz .body
    mov al, r10b
    call .pad
.body:
    xor ecx, ecx
.byte:
    cmp rcx, r14
    jae .after
    mov al, [r12 + rcx]
    call .out
    inc rcx
    jmp .byte
.after:
    test r9d, r9d
    jz .next
    mov al, ' '
    call .pad
    jmp .next

.end:
    test rsi, rsi
    jz .done
    lea rax, [rsi - 1]
    cmp rax, rbx
    cmova rax, rbx
    mov byte [rdi + rax], 0
.done:
    mov rax, rbx
    return

.out:
    cmp rbx, rsi
    jae .counted
    mov [rdi + rbx], al
.counted:
    inc rbx
    ret
.pad:
    test r15, r15
    jle .padded
    call .out
    dec r15
    jmp .pad
.padded:
    ret
endproc

; ---- Каталоги ----

by_name:
    mov rdi, [rdi + Name.text]
    mov rsi, [rsi + Name.text]
    jmp str_cmp

; open_names(каталог, Names): имена, кроме `.` и `..`, по порядку.
proc open_names, rbx, r12, r13, r14
    local %$name, Name_size
    frame
    mov rbx, rsi
    mov r12, rdi
    invoke fill, rbx, 0, Names_size
    sys openat, AT_FDCWD, r12, OPEN_DIR, 0
    test rax, rax
    js .none
    mov r12, rax
.read:
    sys getdents64, r12, &scratch, BLOCK
    test rax, rax
    jle .all
    lea r13, [scratch]
    lea r14, [r13 + rax]
.next:
    lea rdi, [r13 + Dent.name]
    call is_dot
    je .step
    call str_len
    ; Текст растёт на месте, указатели в него не портятся.
    mov rsi, rdi
    invoke put, &rbx + Names.text, rsi, &rax + 1
    mov [%$name + Name.text], rax
    movzx eax, byte [r13 + Dent.type]
    mov [%$name + Name.type], rax
    invoke put, &rbx + Names.list, &%$name, Name_size
.step:
    movzx eax, word [r13 + Dent.len]
    add r13, rax
    cmp r13, r14
    jb .next
    jmp .read
.all:
    sys close, r12
    mov rsi, [rbx + Names.list + Buf.len]
    shr rsi, 4
    mov [rbx + Names.n], rsi
    invoke sort, [rbx + Names.list], rsi, Name_size, &by_name
    mov eax, 1
    return
.none:
    xor eax, eax
    return
endproc

proc close_names, rbx
    mov rbx, rdi
    invoke free_buf, &rbx + Names.list
    invoke free_buf, &rbx + Names.text
    return
endproc

; sort(массив, сколько, размер элемента, сравнение): пирамидой — без памяти и без худшего случая.
; Размер кратен восьми; сравнение получает два адреса и отвечает знаком eax.
proc sort, rbx, r12, r13, r14, r15
    local %$cmp
    local %$top
    frame
    mov rbx, rdi
    mov r13, rsi                ; r13 — конец пирамиды
    mov r12, rdx
    mov [%$cmp], rcx
    shr rsi, 1
    mov [%$top], rsi
.next:
    cmp r13, 1
    jbe .done
    mov r14, [%$top]
    test r14, r14
    jz .take
    dec r14
    mov [%$top], r14
    jmp .sift
.take:
    dec r13
    mov r15, r13
    call .swap                  ; r14 здесь ноль
.sift:
    lea r15, [r14 * 2 + 1]      ; r14 — место, r15 — больший из двух под ним
    cmp r15, r13
    jae .next
    lea rax, [r15 + 1]
    cmp rax, r13
    jae .compare
    mov rdi, r15
    imul rdi, r12
    add rdi, rbx
    lea rsi, [rdi + r12]
    call [%$cmp]
    test eax, eax
    jns .compare
    inc r15
.compare:
    call .pair
    call [%$cmp]
    test eax, eax
    jns .next
    call .swap
    mov r14, r15
    jmp .sift
.done:
    return

.pair:
    mov rdi, r14
    imul rdi, r12
    add rdi, rbx
    mov rsi, r15
    imul rsi, r12
    add rsi, rbx
    ret
.swap:
    call .pair
    mov rcx, r12
.word:
    mov rax, [rdi + rcx - 8]
    xchg rax, [rsi + rcx - 8]
    mov [rdi + rcx - 8], rax
    sub rcx, 8
    jnz .word
    ret
endproc

; real_path(путь, куда) → 1 и путь без симлинков; 0 — такого нет.
proc real_path, rbx, r12
    local %$self, 32
    frame
    mov r12, rsi
    mov rsi, rdi
    sys openat, AT_FDCWD, rsi, O_PATH | O_CLOEXEC, 0
    test rax, rax
    js .none
    mov rbx, rax
    text &%$self, 32, "/proc/self/fd/%u", rbx
    sys readlinkat, AT_FDCWD, &%$self, r12, PATH - 1
    mov rdi, rbx
    mov rbx, rax
    sys close, rdi
    test rbx, rbx
    js .none
    mov byte [r12 + rbx], 0
    mov eax, 1
    return
.none:
    xor eax, eax
    return
endproc
