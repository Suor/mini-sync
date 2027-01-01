; Общее для всех модулей: соглашения, макросы, константы, структуры.
;
; Соглашения о регистрах:
;   аргументы — rdi, rsi, rdx, rcx, r8, r9, ответ — rax, как в System V;
;   rbx, rbp, r12–r15 процедура возвращает прежними, остальные портит, если у неё не сказано иное;
;   rbp — либо кадр (после `frame`), либо обычный сохраняемый регистр;
;   номера записей индекса лежат в 64-битных регистрах с нулями в старшей половине;
;   сравнения (same_*, is_dot) отвечают флагом ZF, как `cmp`, остальные «да/нет» — в eax;
;   ошибка — отрицательный номер в rax, как у ядра; своего errno нет;
;   стек по 16 байт не выравнивается: это нужно только функции из vDSO, она и выравнивает.
bits 64
default rel

; ---- Процедуры ----

; proc имя, сохраняемые регистры…
%macro proc 1-*
    %push proc
    %assign %$saved %0 - 1
    %assign %$locals 0
    %assign %$framed 0
    %1:
    %assign i_ 1
    %rep %$saved
        %rotate 1
        push %1
        %xdefine %$reg%[i_] %1
        %assign i_ i_ + 1
    %endrep
%endmacro
; Место в кадре: `local %$path, PATH`, дальше это [%$path].
%macro local 1-2 8
    %assign %$locals (%$locals + %2 + 7) & ~7
    %xdefine %1 rbp - %$locals
%endmacro
%macro frame 0
    push rbp
    mov rbp, rsp
    sub rsp, %$locals
    %assign %$framed 1
%endmacro
; Флаги после него те же, что до него. rsp может быть любым, если есть кадр.
%macro return 0
    %if %$framed
        leave
    %endif
    %assign i_ %$saved
    %rep %$saved
        pop %$reg%[i_]
        %assign i_ i_ - 1
    %endrep
    ret
%endmacro
%macro endproc 0
    %pop proc
%endmacro

; ---- Аргументы ----

%macro half 2
    %define half_%1 %2
    %define is_half_%2
%endmacro
half rax, eax
half rbx, ebx
half rcx, ecx
half rdx, edx
half rsi, esi
half rdi, edi
half rbp, ebp
half r8, r8d
half r9, r9d
half r10, r10d
half r11, r11d
half r12, r12d
half r13, r13d
half r14, r14d
half r15, r15d

; Строка с нулём на конце среди неизменяемых данных; её метка — в lit_.
%macro literal 1+
    [section .rodata]
    %%text: db %1, 0
    __?SECT?__
    %define lit_ %%text
%endmacro

; load регистр, значение: "строка" (не в одиночных кавычках: это число) и &адрес дают адрес, [память] — 8 байт, `dword [память]` и короче — с нулями сверху.
%macro load 2
    %defstr v_ %2
    %substr c_ v_ 1
    %substr t_ v_ 1, 5
    %if c_ == '"' || c_ == '`'
        literal %2
        lea %1, [lit_]
    %elifidni %1, %2
    %elifidn %2, 0
        xor half_%1, half_%1
    %elif c_ == '&'
        %substr v_ v_ 2, -1
        %deftok v_ v_
        lea %1, [v_]
    %elif t_ == 'dword'
        mov half_%1, %2
    %elif t_ == 'word ' || t_ == 'byte '
        movzx half_%1, %2
    %else
        %define t_ mov %1, %2
        %iftoken %2
            %ifid %2
                %ifdef is_half_%2
                    %define t_ mov half_%1, %2
                %endif
            %endif
        %endif
        t_
    %endif
%endmacro

; Грузятся по порядку: значение не должно лежать в регистре, который уже занят прежним аргументом.
%macro invoke 1-7
    %ifnempty %2
        load rdi, %2
    %endif
    %if %0 > 2
        load rsi, %3
    %endif
    %if %0 > 3
        load rdx, %4
    %endif
    %if %0 > 4
        load rcx, %5
    %endif
    %if %0 > 5
        load r8, %6
    %endif
    %if %0 > 6
        load r9, %7
    %endif
    call %1
%endmacro

; Вызов ядра; кроме ответа портит rcx, r11 и регистры аргументов меняет только загрузкой.
%macro sys 1-7
    %if %0 > 1
        load rdi, %2
    %endif
    %if %0 > 2
        load rsi, %3
    %endif
    %if %0 > 3
        load rdx, %4
    %endif
    %if %0 > 4
        load r10, %5
    %endif
    %if %0 > 5
        load r8, %6
    %endif
    %if %0 > 6
        load r9, %7
    %endif
    mov eax, SYS_%1
    syscall
%endmacro
; ---- Текст ----

%macro push_arg 1
    %iftoken %1
        %ifid %1
            %ifdef half_%1
                push %1
                %exitmacro
            %endif
        %endif
    %endif
    load rax, %1
    push rax
%endmacro
%macro push_args 0-*
    %rep %0
        %rotate -1
        push_arg %1
    %endrep
%endmacro
; text куда, размер, "образец", аргументы… → rax: сколько вышло бы без ограничения; образцы понимает format.
%macro text 3-*
    %if %0 > 3
        push_args %{4:-1}
    %endif
    invoke format, %1, %2, %3, rsp
    lea rsp, [rsp + 8 * (%0 - 3)]
%endmacro
; print буфер, "образец", аргументы…
%macro print 2-*
    %if %0 > 2
        push_args %{3:-1}
    %endif
    invoke print_args, %1, %2, rsp
    lea rsp, [rsp + 8 * (%0 - 2)]
%endmacro
%macro say 1-*
    %if %0 > 1
        push_args %{2:-1}
    %endif
    invoke say_args, %1, rsp
    lea rsp, [rsp + 8 * (%0 - 1)]
%endmacro
; Не возвращается.
%macro die 1-*
    %if %0 > 1
        push_args %{2:-1}
    %endif
    invoke die_args, %1, rsp
%endmacro

; ---- Ядро ----

SYS_read equ 0
SYS_write equ 1
SYS_close equ 3
SYS_fstat equ 5
SYS_mmap equ 9
SYS_munmap equ 11
SYS_rt_sigaction equ 13
SYS_pread64 equ 17
SYS_pwrite64 equ 18
SYS_madvise equ 28
SYS_socket equ 41
SYS_connect equ 42
SYS_sendto equ 44
SYS_recvfrom equ 45
SYS_bind equ 49
SYS_listen equ 50
SYS_setsockopt equ 54
SYS_getsockopt equ 55
SYS_execve equ 59
SYS_uname equ 63
SYS_flock equ 73
SYS_fsync equ 74
SYS_ftruncate equ 77
SYS_fchmod equ 91
SYS_getdents64 equ 217
SYS_clock_gettime equ 228
SYS_exit_group equ 231
SYS_inotify_add_watch equ 254
SYS_inotify_rm_watch equ 255
SYS_openat equ 257
SYS_mkdirat equ 258
SYS_newfstatat equ 262
SYS_linkat equ 265
SYS_unlinkat equ 263
SYS_symlinkat equ 266
SYS_readlinkat equ 267
SYS_fchmodat equ 268
SYS_ppoll equ 271
SYS_sync_file_range equ 277
SYS_utimensat equ 280
SYS_timerfd_create equ 283
SYS_timerfd_settime equ 286
SYS_accept4 equ 288
SYS_inotify_init1 equ 294
SYS_prlimit64 equ 302
SYS_syncfs equ 306
SYS_renameat2 equ 316
SYS_copy_file_range equ 326
SYS_io_uring_setup equ 425
SYS_io_uring_enter equ 426
SYS_openat2 equ 437

ENOENT equ 2
EINTR equ 4
EAGAIN equ 11
EEXIST equ 17
ENAMETOOLONG equ 36
ENOTEMPTY equ 39
EINPROGRESS equ 115

AT_FDCWD equ -100
AT_SYMLINK_NOFOLLOW equ 0x100
AT_REMOVEDIR equ 0x200
AT_SYMLINK_FOLLOW equ 0x400
AT_EMPTY_PATH equ 0x1000
O_RDONLY equ 0
O_WRONLY equ 1
O_RDWR equ 2
O_CREAT equ 0x40
O_EXCL equ 0x80
O_TRUNC equ 0x200
O_APPEND equ 0x400
O_NONBLOCK equ 0x800
O_DIRECTORY equ 0x10000
O_NOFOLLOW equ 0x20000
O_TMPFILE equ 0x400000 | O_DIRECTORY
O_CLOEXEC equ 0x80000
O_PATH equ 0x200000
OPEN_DIR equ O_RDONLY | O_DIRECTORY | O_CLOEXEC
RESOLVE_NO_SYMLINKS equ 4
RESOLVE_BENEATH equ 8
RENAME_NOREPLACE equ 1
RENAME_EXCHANGE equ 2
SYNC_FILE_RANGE_WRITE equ 2
UTIME_NOW equ 0x3fffffff
LOCK_EX equ 2
LOCK_NB equ 4

S_IFMT equ 0xf000
S_IFDIR equ 0x4000
S_IFREG equ 0x8000
S_IFLNK equ 0xa000
DT_DIR equ 4

PROT_READ equ 1
PROT_WRITE equ 2
MAP_SHARED equ 1
MAP_PRIVATE equ 2
MAP_ANONYMOUS equ 0x20
MAP_NORESERVE equ 0x4000
MADV_DONTNEED equ 4
MADV_NOHUGEPAGE equ 15
PAGE equ 4096

CLOCK_REALTIME equ 0
CLOCK_MONOTONIC equ 1
CLOCK_REALTIME_COARSE equ 5

IN_MODIFY equ 0x2
IN_ATTRIB equ 0x4
IN_CLOSE_WRITE equ 0x8
IN_MOVED_FROM equ 0x40
IN_MOVED_TO equ 0x80
IN_CREATE equ 0x100
IN_DELETE equ 0x200
IN_MOVE_SELF equ 0x800
IN_Q_OVERFLOW equ 0x4000
IN_IGNORED equ 0x8000
IN_ONLYDIR equ 0x1000000
IN_EXCL_UNLINK equ 0x4000000
IN_ISDIR equ 0x40000000

AF_UNIX equ 1
AF_INET equ 2
SOCK_STREAM equ 1
SOCK_NONBLOCK equ O_NONBLOCK
SOCK_CLOEXEC equ O_CLOEXEC
SOL_SOCKET equ 1
SO_REUSEADDR equ 2
SO_ERROR equ 4
SO_KEEPALIVE equ 9
SO_RCVTIMEO equ 20
SO_SNDTIMEO equ 21
IPPROTO_TCP equ 6
TCP_NODELAY equ 1
TCP_KEEPIDLE equ 4
TCP_KEEPINTVL equ 5
TCP_KEEPCNT equ 6
TCP_CONGESTION equ 13
TCP_USER_TIMEOUT equ 18
TCP_NOTSENT_LOWAT equ 25
TCP_RTO_MAX_MS equ 44
MSG_NOSIGNAL equ 0x4000
POLLIN equ 1
POLLOUT equ 4
SIGPIPE equ 13

struc Stat
    .dev resq 1
    .ino resq 1
    .nlink resq 1
    .mode resd 1
    resd 3
    .rdev resq 1
    .size resq 1
    resq 2
    .atime resq 2
    .mtime resq 1
    .mtime_nsec resq 1
    resq 5
endstruc
struc Dent
    .ino resq 1
    .off resq 1
    .len resw 1
    .type resb 1
    .name:
endstruc
struc Event
    .wd resd 1
    .mask resd 1
    .cookie resd 1
    .len resd 1
    .name:
endstruc
struc InetAddr
    .family resw 1
    .port resw 1
    .ip resd 1
    resq 1
endstruc
struc UnixAddr
    .family resw 1
    .path resb 108
endstruc
; Кольцо io_uring: смещения очередей, вызов и его итог
struc RingParams
    .sq_entries resd 1
    .cq_entries resd 1
    resd 3
    .features resd 1
    resd 4
    resd 1
    .sq_tail resd 1
    resd 4
    .sq_array resd 1
    resd 3
    resd 1
    .cq_tail resd 1
    resd 3
    .cq_cqes resd 1
    resd 4
endstruc
struc RingCall
    .op resb 1
    resb 3
    .fd resd 1
    resq 3
    .user resq 1
    resq 3
endstruc
struc RingDone
    .user resq 1
    .res resd 1
    resd 1
endstruc
RING_FSYNC equ 3
RING_WAIT equ 1
RING_SINGLE_MMAP equ 1
RING_CALLS equ 0x10000000

struc PollFd
    .fd resd 1
    .events resw 1
    .revents resw 1
endstruc

; ---- Программа ----

SECOND equ 1000000000
NIL equ 0xffffffff
PATH equ 4096
BLOCK equ 128 << 10

; Свои причины идут за пределами номеров ядра.
E_CHANGED equ -1001
E_STOPPED equ -1002
E_PEER equ -1003
E_WAIT equ -1004
E_NAME equ -1005
E_TORN equ -1006
E_CLOSED equ -1007
E_WRONG equ -1008
E_CONFIG equ -1009
E_WOKE equ -1010

K_FILE equ 1
K_DIR equ 2
K_LINK equ 3
K_OTHER equ 4
; Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
SWAPPED equ 0x8000
; Писали после последней сверки. Не для пира и не для журнала.
TOUCHED equ 0x4000

; Заполнение после kind — всегда нули: сравнивают по восемь байт.
struc Meta
    .size resq 1
    .mtime resq 1
    .ino resq 1   ; только у файла, 0 — неизвестен
    .mode resw 1
    .kind resb 1
    resb 5
endstruc

; Растущий массив: адреса зарезервированы сразу, поэтому указатели внутрь не портятся, а память занимает только записанное.
struc Buf
    .p resq 1
    .len resq 1
endstruc
; Чтение с места .p до .end; нехватка ставит .bad и отдаёт нули.
struc Cur
    .p resq 1
    .end resq 1
    .bad resq 1
endstruc

struc Name
    .text resq 1
    .type resq 1
endstruc
struc Names
    .n resq 1
    .list resb Buf_size
    .text resb Buf_size
endstruc

struc Pat
    .open resb 1
    .dir resb 1
    .at resb 1
    resb 1
    .depth resd 1
    .len resq 1
    .text resq 1
endstruc
; apart — пути, закрытые безусловно: другие папки и своё состояние.
struc Rules
    .pats resq 1
    .n resq 1
    .apart resq 1
    .napart resq 1
endstruc
; Ответ step и gate. Меньшее — каталог закрыт, но в глубину ведёт правило не раньше этого по счёту.
OPEN equ NIL
SHUT equ NIL - 1

; name — путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны.
struc Folder
    .name resq 1
    .root resq 1
    .rules resb Rules_size
    .stopped resq 1
    .err resb 512
endstruc
struc Config
    .name resq 1
    .addr resb InetAddr_size
    .peer resq 1
    .peer_addr resb InetAddr_size
    .folders resq 1
    .nfolders resq 1
    .hash resq 1
endstruc

ABSENT equ 0 ; имя встретилось, но в индексе его нет
LIVE equ 1
DEAD equ 2   ; удалён; хранит версию удаления
HIDDEN equ 3 ; закрыт правилами на этой машине: не отправляется и не принимается

struc Entry
    ; У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
    .size resq 1
    .mtime resq 1
    .ino resq 1
    .seq resq 1  ; 0 — пир уже знает эту версию
    .ver resd 2
    .parent resd 1
    .next resd 1
    .child resd 1
    .name resd 1
    .wd resd 1
    .need resd 1 ; номер в needs плюс один
    .mode resw 1
    .name_len resb 1
    .kind resb 1
    .state resb 1
    .seen resb 1
    .dirty resb 1
    .hot resb 1  ; уже отправлен без паузы, следующая правка ждёт тишины
endstruc
; entry регистр, номер → адрес записи
%macro entry 2
    imul %1, %2, Entry_size
    add %1, [ents]
%endmacro
; name_at регистр, адрес записи → её имя
%macro name_at 2
    mov half_%1, [%2 + Entry.name]
    add %1, [names + Buf.p]
%endmacro
%macro folder 2
    imul %1, %2, Folder_size
    add %1, [folders]
%endmacro

; Запись в том виде, в каком она идёт по сети и в журнал.
struc Rec
    .m resb Meta_size
    .ver resq 1
    .seq resq 1
    .path resq 1
    .path_len resq 1
    .target resq 1
    .target_len resq 1
    .folder resd 1
    .state resd 1
endstruc

; Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
BATCH equ 512
IDLE equ 0
ASKED equ 1
READY equ 2
FAILED equ 3
DONE equ 4
BROKEN equ 5 ; запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом
struc Need
    .id resd 1
    .dead resb 1
    .st resb 1
    .resume resb 1 ; блоки берутся из partial
    .nameless resb 1 ; временный файл без имени
    .m resb Meta_size
    .ver resq 1
    .target resd 1 ; место и длина в targets
    .target_len resd 1
    .src resq 1    ; откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
    .src_m resb Meta_size ; с которой сняты хеши: только такая копия совпадёт с ответом
    .err resq 1
    .git resb 1    ; внутри .git
    resb 7
endstruc
%macro need 2
    imul %1, %2, Need_size
    add %1, [needs]
%endmacro

HELLO equ 1
ENTRIES equ 2
SYNCED equ 3
REQUEST equ 4
DATA equ 5
END equ 6
CONTENT equ 7
