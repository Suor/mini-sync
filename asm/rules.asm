; Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.

AT_NAME equ 0  ; без `/`: сравнивается с именем на любом уровне
AT_DEPTH equ 1 ; `/a/b`: только пути этой глубины
AT_PATH equ 2  ; `/a/**/b`: весь путь

section .text

; class(образец, его конец, знак) → rax — длина класса `[...]` в начале образца, 0 — это не класс; edx — подошёл ли знак
proc class, rbx, r12, r13
    mov rbx, rdi
    movzx r12d, dl
    mov rdx, rsi
    sub rdx, rdi
    sub rdx, 2
    jle .none
    invoke find, &rbx + 2, ']', rdx
    test rax, rax
    jz .none
    lea rcx, [rbx + 1]          ; rcx — место внутри скобок, rax — закрывающая
    xor r13d, r13d              ; отрицание
    cmp byte [rcx], '!'
    je .negated
    cmp byte [rcx], '^'
    jne .items
.negated:
    inc r13d
    inc rcx
.items:
    xor edx, edx
.item:
    cmp rcx, rax
    jae .done
    lea rsi, [rcx + 2]
    cmp rsi, rax
    jae .single
    cmp byte [rcx + 1], '-'
    jne .single
    cmp r12b, [rcx]
    jb .past
    cmp r12b, [rcx + 2]
    ja .past
    mov edx, 1
.past:
    add rcx, 3
    jmp .item
.single:
    cmp r12b, [rcx]
    jne .step
    mov edx, 1
.step:
    inc rcx
    jmp .item
.done:
    xor edx, r13d
    cmp r12b, '/'
    jne .sized
    xor edx, edx
.sized:
    inc rax
    sub rax, rbx
    return
.none:
    xor eax, eax
    return
endproc

; glob(образец, его конец, строка, её конец) → совпало ли.
; `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
proc glob, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
.next:
    cmp rbx, r12
    jae .end
    cmp byte [rbx], '*'
    jne .one
    inc rbx
    xor r15d, r15d              ; r15 — это `**`
    cmp rbx, r12
    jae .last_star
    cmp byte [rbx], '*'
    jne .star
    inc r15d
    inc rbx
    cmp rbx, r12
    jae .yes
    cmp byte [rbx], '/'
    jne .star
    invoke glob, &rbx + 1, r12, r13, r14
    test eax, eax
    jnz .yes
.star:
    invoke glob, rbx, r12, r13, r14
    test eax, eax
    jnz .yes
    cmp r13, r14
    je .no
    test r15d, r15d
    jnz .longer
    cmp byte [r13], '/'
    je .no
.longer:
    inc r13
    jmp .star
.last_star:
    mov rdx, r14
    sub rdx, r13
    invoke find, r13, '/', rdx
    test rax, rax
    jz .yes
    jmp .no

.one:
    cmp r13, r14
    je .no
    mov al, [rbx]
    cmp al, '['
    je .class
    cmp al, '?'
    je .any
    cmp al, '\'
    je .quoted
.plain:
    mov al, [rbx]
    inc rbx
    cmp al, [r13]
    jne .no
    inc r13
    jmp .next
.quoted:
    lea rax, [rbx + 1]
    cmp rax, r12
    cmovb rbx, rax
    jmp .plain
.any:
    inc rbx
    cmp byte [r13], '/'
    je .no
    inc r13
    jmp .next
.class:
    invoke class, rbx, r12, byte [r13]
    test rax, rax
    jz .plain
    test edx, edx
    jz .no
    add rbx, rax
    inc r13
    jmp .next

.end:
    cmp r13, r14
    jne .no
.yes:
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; depth_of(путь, длина) → сколько в нём частей
depth_of:
    mov eax, 1
.next:
    test rsi, rsi
    jz .done
    dec rsi
    cmp byte [rdi + rsi], '/'
    jne .next
    inc eax
    jmp .next
.done:
    ret

; parse_pat(строка, длина, Pat) → годится ли правило
proc parse_pat, rbx, r12, r13, r14, r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d              ; r14 — начинается ли с `/`
    mov byte [r13 + Pat.open], 1
    mov byte [r13 + Pat.dir], 0
    cmp byte [rbx], '!'
    jne .opened
    mov byte [r13 + Pat.open], 0
    inc rbx
    dec r12
.opened:
    test r12, r12
    jz .no
    cmp byte [rbx + r12 - 1], '/'
    jne .root
    mov byte [r13 + Pat.dir], 1
    dec r12
    jz .no
.root:
    cmp byte [rbx], '/'
    jne .rooted
    inc r14d
    inc rbx
    dec r12
.rooted:
    ; В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
    invoke find, rbx, '{', r12
    test rax, rax
    jnz .no

    mov r15, rbx                ; r15 — очередная часть пути
.part:
    lea rdx, [rbx + r12]
    sub rdx, r15
    push rdx
    invoke find, r15, '/', rdx
    pop rsi                     ; длина части: до `/` или до конца
    test rax, rax
    jz .measured
    mov rsi, rax
    sub rsi, r15
.measured:
    push rax
    test rsi, rsi
    jz .bad_part
    invoke is_dots, r15, rsi
    je .bad_part
    cmp rsi, 2
    je .good_part
    invoke has, r15, rsi, "**"
    test eax, eax
    jnz .bad_part
.good_part:
    pop rax
    lea r15, [rax + 1]
    test rax, rax
    jnz .part

    mov byte [r13 + Pat.at], AT_NAME
    test r14d, r14d
    jnz .long
    invoke find, rbx, '/', r12
    test rax, rax
    jz .kept
.long:
    mov byte [r13 + Pat.at], AT_DEPTH
    invoke has, rbx, r12, "**"
    test eax, eax
    jz .kept
    mov byte [r13 + Pat.at], AT_PATH
.kept:
    invoke depth_of, rbx, r12
    mov [r13 + Pat.depth], eax
    mov [r13 + Pat.len], r12
    invoke copy_text, rbx, r12
    mov [r13 + Pat.text], rax
    mov eax, 1
    return
.bad_part:
    pop rax
.no:
    xor eax, eax
    return
endproc

; leads(Pat, путь, его конец) → может ли совпасть что-то внутри этого каталога
proc leads, rbx, r12, r13, r14, r15, rbp
    mov rbx, [rdi + Pat.text]
    mov r12, [rdi + Pat.len]
    add r12, rbx
    mov r13, rsi
    mov r14, rdx
.next:
    mov rdx, r12
    sub rdx, rbx
    invoke find, rbx, '/', rdx
    mov r15, rax                ; конец части образца или 0
    mov rdx, r14
    sub rdx, r13
    invoke find, r13, '/', rdx
    mov rbp, rax                ; конец части пути или 0
    mov rax, r15
    test r15, r15
    cmovz rax, r12
    sub rax, rbx
    cmp rax, 2
    jne .named
    cmp word [rbx], '**'
    je .yes
.named:
    test r15, r15
    jz .no
    mov rcx, rbp
    test rbp, rbp
    cmovz rcx, r14
    invoke glob, rbx, r15, r13, rcx
    test eax, eax
    jz .no
    test rbp, rbp
    jz .yes
    lea rbx, [r15 + 1]
    lea r13, [rbp + 1]
    jmp .next
.yes:
    mov eax, 1
    return
.no:
    xor eax, eax
    return
endproc

; sum_rules(Rules, начало) → хеш правил
proc sum_rules, rbx, r12, r13, r14
    local %$kind
    frame
    mov rbx, rdi
    mov r14, rsi
    mov r12, [rbx + Rules.pats]
    mov r13, [rbx + Rules.n]
.pat:
    test r13, r13
    jz .paths
    mov al, [r12 + Pat.open]
    mov [%$kind], al
    mov al, [r12 + Pat.dir]
    mov [%$kind + 1], al
    cmp byte [r12 + Pat.at], AT_NAME
    sete [%$kind + 2]
    invoke xxh64, &%$kind, 3, r14
    invoke xxh64, [r12 + Pat.text], [r12 + Pat.len], rax
    mov r14, rax
    add r12, Pat_size
    dec r13
    jmp .pat
.paths:
    mov r12, [rbx + Rules.apart]
    mov r13, [rbx + Rules.napart]
.path:
    test r13, r13
    jz .done
    mov rdi, [r12]
    call str_len
    invoke xxh64, rdi, rax, r14
    mov r14, rax
    add r12, 8
    dec r13
    jmp .path
.done:
    mov rax, r14
    return
endproc

; step(Rules, что с каталогом над ним, путь, длина, каталог ли) → что с путём
proc step, rbx, r12, r13, r14, r15
    local %$up
    local %$dir
    local %$level
    local %$name
    local %$len
    local %$end
    frame
    cmp esi, SHUT
    je .shut
    mov rbx, rdi
    mov [%$up], esi
    mov r12, rdx
    mov r13, rcx
    mov [%$dir], r8d

    xor r14d, r14d
.apart:
    cmp r14, [rbx + Rules.napart]
    jae .open_so_far
    mov rax, [rbx + Rules.apart]
    invoke same_as, [rax + r14 * 8], r12, r13
    je .shut
    inc r14
    jmp .apart

.open_so_far:
    lea rax, [r12 + r13]
    mov [%$end], rax
    mov qword [%$name], 0       ; имя и глубина нужны не всяким правилам
    mov dword [%$level], 0
    mov [%$len], r13
    ; r14 — правила до этого каталог уже закрыли, r15 — очередное с конца.
    xor eax, eax
    mov r14d, [%$up]
    cmp r14d, OPEN
    cmove r14d, eax
    mov r15, [rbx + Rules.n]
.rule:
    cmp r15, r14
    jbe .unmatched
    dec r15
    imul r13, r15, Pat_size
    add r13, [rbx + Rules.pats]
    cmp byte [r13 + Pat.dir], 0
    je .kind
    cmp dword [%$dir], 0
    je .rule
.kind:
    mov rdx, r12
    cmp byte [r13 + Pat.at], AT_PATH
    je .match
    cmp byte [r13 + Pat.at], AT_NAME
    je .by_name
    mov eax, [%$level]
    test eax, eax
    jnz .deep
    invoke depth_of, r12, [%$len]
    mov [%$level], eax
.deep:
    cmp [r13 + Pat.depth], eax
    mov rdx, r12
    jne .rule
    jmp .match
.by_name:
    mov rdx, [%$name]
    test rdx, rdx
    jnz .named
    invoke find_last, r12, '/', [%$len]
    test rax, rax
    lea rdx, [rax + 1]
    cmovz rdx, r12
    mov [%$name], rdx
.named:
    cmp dword [%$up], OPEN
    je .match
    ; Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
    cmp byte [r13 + Pat.open], 0
    jne .rule
.match:
    mov rdi, [r13 + Pat.text]
    mov rsi, [r13 + Pat.len]
    add rsi, rdi
    invoke glob, rdi, rsi, rdx, [%$end]
    test eax, eax
    jz .rule
    cmp byte [r13 + Pat.open], 0
    jne .open
    lea r14, [r15 + 1]
    jmp .closed
.unmatched:
    cmp dword [%$up], OPEN
    je .open

.closed:
    cmp dword [%$dir], 0
    je .shut
    mov r15, r14
.deeper:
    cmp r15, [rbx + Rules.n]
    jae .shut
    imul r13, r15, Pat_size
    add r13, [rbx + Rules.pats]
    inc r15
    cmp byte [r13 + Pat.open], 0
    je .deeper
    cmp byte [r13 + Pat.at], AT_NAME
    je .deeper
    invoke leads, r13, r12, [%$end]
    test eax, eax
    jz .deeper
    mov eax, r14d
    return
.open:
    mov eax, OPEN
    return
.shut:
    mov eax, SHUT
    return
endproc

; gate(Rules, путь, длина, каталог ли) → то же от корня папки
proc gate, rbx, r12, r13, r14, r15, rbp
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    xor r15d, r15d              ; r15 — длина разобранного начала
    mov ebp, OPEN
.next:
    cmp r15, r13
    jae .done
    inc r15
    mov r8d, r14d
    cmp r15, r13
    je .step
    mov r8d, 1                  ; начало пути — всегда каталог
    cmp byte [r12 + r15], '/'
    jne .next
.step:
    invoke step, rbx, ebp, r12, r15, r8
    mov ebp, eax
    jmp .next
.done:
    mov eax, ebp
    return
endproc
