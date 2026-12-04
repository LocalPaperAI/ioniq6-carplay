# vbtd-51 SPP receive tap, v3. Linked at 0x490ec1, inside VBTSppManager::VBTSppReceivedDataCfm,
# whose body is dead in this build (it returns at once for every real event); its first byte
# becomes `ret`. Two entry points:
#
# 1. open_kick - replaces `call UIPC_Open_Client` in BrcmSpp::BrcmSppRxOpenEvt (every SPP connection,
#    inbound or outbound, opens its UIPC data channel there). BSA's DG server only forwards RFCOMM
#    data to the app after the app sends UIPC_Ioctl(ch, UIPC_REQ_RX_READY=8) (server side:
#    bsa_sv_dg_uipc_evt_hdlr -> bsa_sv_dg_data_uipc_flow_to_app_on). vbtd never sends it (its only
#    UIPC_Ioctl is request 7, TX ready, in BrcmSpp_send), so the phone's bytes stay parked in the
#    server. We open as before, then send request 8. Marker {0xF0, 0, ioctl result, ch}.
#
# 2. _start - BrcmSpp_uipc_cback(BT_HDR *p), entered via a 5-byte jmp over its first three pushes:
#    event 3 (UIPC_RX_DATA, payload inline - how the in-process server delivers): tee header +
#             payload to the FIFO. No re-arm here: the in-process path is synchronous and a
#             nested ioctl could recurse once per queued buffer.
#    event 4 (UIPC_RX_DATA_READY): marker, drain with UIPC_Read_Client (non-blocking, <= 64 reads),
#             each chunk as {3, n, 0, ch}, then re-arm with request 8.
#    other:   marker {event, 0, 0, ls} only.
#    Then the original function runs unchanged.
#
# Records go to the FIFO /run/iap2bt/rx (O_WRONLY|O_NONBLOCK: no reader -> open fails -> dropped).
# Raw syscalls plus direct calls into vbtd's own UIPC client functions; nothing imported.
        .intel_syntax noprefix
        .set    UIPC_OPEN, 0x922880     # UIPC_Open_Client(ch, cback) -> bool (al)
        .set    UIPC_READ, 0x923020     # UIPC_Read_Client(ch, u16 *evt, u8 *buf, u16 len) -> bytes
        .set    UIPC_IOCTL, 0x9231b0    # UIPC_Ioctl_Client(ch, request, void *param) -> bool
        .set    SPP_SEND, 0x786d50      # BrcmSpp_send(unsigned con, u8 *data, int len) -> int
        .set    CON_OF_UIPC, 0x77e520   # BrcmSpp_con_get_from_uipc(u8 ch) -> connection index
        .set    PTHREAD_CREATE, 0x324cb0  # PLT
        .set    USLEEP, 0x3259d0        # PLT
        .set    RESUME, 0x7864e6
        .set    TXFRAME, 1028           # tx FIFO frame: u16 uipc channel, u16 len, 1024 payload
        .set    TXSTACK, 1040           # 1028 rounded; = 0 mod 16 after 5 pushes
        .set    BUF, 48                 # ready frame: [0,32) iov  [32,40) hdr  [48,48+1024) buf
        .set    FRAME, 1080             # 48 + 1024 + 8; = 8 mod 16 keeps the calls aligned
        .globl  _start
        .globl  open_kick
_start:
        cmp     word ptr [rdi], 3
        je      inline_data
        cmp     word ptr [rdi], 4
        je      ready

# ---- other events: marker only ------------------------------------------------------------
        push    rdi
        movzx   edx, word ptr [rdi + 6]
        movzx   edi, word ptr [rdi]
        xor     esi, esi
        call    put_marker
        pop     rdi
        jmp     resume

# ---- event 3: tee the inline payload ------------------------------------------------------
inline_data:
        push    rdi
        push    rbx
        sub     rsp, 32
        mov     rbx, rdi
        call    fifo_open
        test    rax, rax
        js      inline_done
        mov     r8, rax
        mov     [rsp], rbx              # iov[0] = { hdr, 8 }
        mov     qword ptr [rsp + 8], 8
        movzx   eax, word ptr [rbx + 4] # offset
        lea     rax, [rbx + rax + 8]
        mov     [rsp + 16], rax         # iov[1] = { hdr + 8 + offset, len }
        movzx   eax, word ptr [rbx + 2]
        mov     [rsp + 24], rax
        mov     rdi, r8
        mov     rsi, rsp
        mov     edx, 2
        mov     eax, 20                 # writev
        syscall
        mov     rdi, r8
        mov     eax, 3                  # close
        syscall
inline_done:
        add     rsp, 32
        pop     rbx
        pop     rdi
        jmp     resume

# ---- event 4: read the channel ourselves, forward, re-arm ---------------------------------
ready:
        push    rdi
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, FRAME
        movzx   r12d, word ptr [rdi + 6]        # layer_specific = UIPC channel id
        mov     edi, 4
        xor     esi, esi
        mov     edx, r12d
        call    put_marker
        call    fifo_open
        mov     r13, rax                        # fd, or negative: drain and drop
        mov     word ptr [rsp + 36], 0          # offset field of the data records
        mov     word ptr [rsp + 38], r12w
        mov     r15d, 64
drain:
        mov     edi, r12d
        xor     esi, esi
        lea     rdx, [rsp + BUF]
        mov     ecx, 1024
        call    UIPC_READ
        test    eax, eax
        jz      rearm
        mov     r14d, eax
        mov     word ptr [rsp + 32], 3          # record {3, n, 0, ch} + data
        mov     word ptr [rsp + 34], r14w
        call    emit
        dec     r15d
        jnz     drain
rearm:
        mov     edi, r12d
        mov     esi, 8                          # UIPC_REQ_RX_READY
        xor     edx, edx
        call    UIPC_IOCTL
        test    r13, r13
        js      ready_done
        mov     rdi, r13
        mov     eax, 3                          # close
        syscall
ready_done:
        add     rsp, FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        pop     rdi

resume:
        push    r15
        push    r14
        push    r13
        jmp     RESUME

# ---- UIPC_Open_Client wrapper: open, then switch receive flow on ---------------------------
# Called with the open's own arguments (edi = channel, rsi = callback); returns its result.
open_kick:
        push    rbx                             # entry rsp = 8 mod 16 -> now 0: call aligned
        mov     ebx, edi
        call    UIPC_OPEN
        test    al, al
        jz      kick_done
        push    rax
        sub     rsp, 8
        mov     edi, ebx
        mov     esi, 8                          # UIPC_REQ_RX_READY
        xor     edx, edx
        call    UIPC_IOCTL
        movzx   esi, al                         # marker {0xF0, 0, ioctl result, ch}
        mov     edi, 0xF0
        mov     edx, ebx
        call    put_marker
        # one TX thread per vbtd process: whoever creates the lock file starts it
        lea     rdi, [rip + txlock]
        mov     esi, 0x800c1                    # O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC
        mov     edx, 0644
        mov     eax, 2                          # open
        syscall
        test    rax, rax
        js      no_thread
        mov     rdi, rax
        mov     eax, 3                          # close
        syscall
        sub     rsp, 16                         # pthread_t; rsp stays 0 mod 16
        mov     rdi, rsp
        xor     esi, esi
        lea     rdx, [rip + tx_thread]
        xor     ecx, ecx
        call    PTHREAD_CREATE
        add     rsp, 16
no_thread:
        add     rsp, 8
        pop     rax
kick_done:
        pop     rbx
        ret

# ---- TX thread: the bridge's frames -> BrcmSpp_send on the right connection ------------------
# vbtd's D-Bus SerialPort.SendData passes an empty address to VBTSppManager::SendData, which then
# logs "Not connected" and drops everything. We send the way vbtd's own path ends up sending:
# BrcmSpp_send(connection, data, len), with its flow control. Frames come from the FIFO
# /run/iap2bt/tx as fixed 1028-byte writes (atomic, so every read is exactly one frame).
# Marker {0xF2,0,0,0} when the thread starts, {0xF1, 0, send result, ch} per frame sent.
tx_thread:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, TXSTACK
        mov     edi, 0xF2
        xor     esi, esi
        xor     edx, edx
        call    put_marker
tx_open:
        lea     rdi, [rip + txpath]
        mov     esi, 0x80000                    # O_RDONLY | O_CLOEXEC; blocks until a writer opens
        xor     edx, edx
        mov     eax, 2                          # open
        syscall
        test    rax, rax
        jns     tx_opened
        mov     edi, 500000
        call    USLEEP
        jmp     tx_open
tx_opened:
        mov     r12, rax
tx_read:
        mov     rdi, r12
        mov     rsi, rsp
        mov     edx, TXFRAME
        xor     eax, eax                        # read
        syscall
        test    rax, rax
        jle     tx_reopen                       # writer gone (EOF) or error
        cmp     rax, TXFRAME
        jne     tx_read
        movzx   r13d, word ptr [rsp]            # uipc channel
        movzx   r14d, word ptr [rsp + 2]        # payload length
        test    r14d, r14d
        jz      tx_read
        cmp     r14d, 1024
        ja      tx_read
        mov     edi, r13d
        call    CON_OF_UIPC
        cmp     eax, 6                          # vbtd has connections 0..6
        ja      tx_read
        mov     edi, eax
        lea     rsi, [rsp + 4]
        mov     edx, r14d
        call    SPP_SEND
        mov     esi, eax                        # marker {0xF1, 0, result, ch}
        mov     edi, 0xF1
        mov     edx, r13d
        call    put_marker
        jmp     tx_read
tx_reopen:
        mov     rdi, r12
        mov     eax, 3                          # close
        syscall
        mov     edi, 200000
        call    USLEEP
        jmp     tx_open

# ---- helpers (syscalls only; clobber rax rcx rdx rsi rdi r8 r11) ---------------------------
# put_marker: write the 8-byte record {di, 0, si, dx} to the FIFO.
put_marker:
        sub     rsp, 24
        mov     word ptr [rsp], di
        mov     word ptr [rsp + 2], 0
        mov     word ptr [rsp + 4], si
        mov     word ptr [rsp + 6], dx
        call    fifo_open
        test    rax, rax
        js      marker_out
        mov     r8, rax
        mov     rdi, r8
        mov     rsi, rsp
        mov     edx, 8
        mov     eax, 1                          # write
        syscall
        mov     rdi, r8
        mov     eax, 3                          # close
        syscall
marker_out:
        add     rsp, 24
        ret

# emit (from `ready` only): writev(r13, {hdr at caller rsp+32, 8}, {caller rsp+BUF, r14}).
emit:
        test    r13, r13
        js      emit_ret
        lea     rax, [rsp + 8 + 32]
        mov     [rsp + 8], rax
        mov     qword ptr [rsp + 8 + 8], 8
        lea     rax, [rsp + 8 + BUF]
        mov     [rsp + 8 + 16], rax
        mov     [rsp + 8 + 24], r14
        mov     rdi, r13
        lea     rsi, [rsp + 8]
        mov     edx, 2
        mov     eax, 20                         # writev
        syscall
emit_ret:
        ret

fifo_open:
        lea     rdi, [rip + path]
        mov     esi, 0x80801                    # O_WRONLY | O_NONBLOCK | O_CLOEXEC
        xor     edx, edx
        mov     eax, 2                          # open
        syscall
        ret

path:
        .asciz  "/run/iap2bt/rx"
txpath:
        .asciz  "/run/iap2bt/tx"
txlock:
        .asciz  "/run/iap2bt/txlock"
