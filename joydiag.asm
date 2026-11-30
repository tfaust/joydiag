; =====================================================================
;  JOYDIAG v1.0 - C64 joystick / CIA1 / control-port diagnostic cartridge
;
;  Build     : 64tass -C -b -a -o joydiag.bin joydiag.asm
;              python3 make_crt.py joydiag.bin joydiag.crt
;  Target    : 8K "normal" cartridge at $8000, CBM80 autostart
;
;  Design rules
;   * Never calls the KERNAL or BASIC after the reset-time cartridge
;     check.  A damaged CIA1 can hang KERNAL IRQ code; this can't.
;   * Never uses interrupts.  All CIA/VIC interrupt sources are masked.
;   * Keyboard is read straight from the CIA1 matrix.
;
;  Control port wiring (both ports go ONLY to CIA1 = U1, $DC00-$DC0F)
;      Port 2 -> CIA1 Port A ($DC00)   PA0-PA4 = U1 pins 2-6
;      Port 1 -> CIA1 Port B ($DC01)   PB0-PB4 = U1 pins 10-14
;      Switches are active low: closed = 0 = shown as ON
;      Control port pin 1=UP 2=DOWN 3=LEFT 4=RIGHT 6=FIRE
;      Control port pin 9 = POT X, pin 5 = POT Y (-> SID via 4066 mux,
;      mux selected by CIA1 PA6/PA7)
; =====================================================================

SCR     = $0400                 ; screen RAM
COLRAM  = $d800                 ; colour RAM

C_WHITE  = 1
C_RED    = 2
C_CYAN   = 3
C_GREEN  = 5
C_YELLOW = 7
C_LRED   = 10
C_DGREY  = 11
C_MGREY  = 12
C_LGREEN = 13
C_LGREY  = 15

; ---- zero page variables (KERNAL is not running, so these are free) ----
tp      = $10                   ; word  text-table pointer
dp      = $12                   ; word  screen destination pointer
cp      = $14                   ; word  colour destination pointer
tcol    = $16                   ; current text colour
joy     = $17                   ; 2 bytes: joy+0 = Port 1 ($DC01), joy+1 = Port 2 ($DC00)
potx    = $19                   ; 2 bytes: POT X for port 1, port 2
poty    = $1b                   ; 2 bytes: POT Y for port 1, port 2
sel     = $1d                   ; paddle mux selection currently active (0 = port 1, 1 = port 2)
frames  = $1e                   ; frame counter
runs    = $1f                   ; 2 bytes: self-test run count
fails   = $21                   ; failed self-test run count (saturates at $FF)
res     = $22                   ; 6 bytes: self-test results (0 = pass)
kcnt    = $28                   ; key debounce counter
tmp     = $29                   ; scratch

; ---- text encoding: ASCII -> C64 screen codes (set 1, upper case) ----
        .enc "scr"
        .cdef " ?", $20         ; space..? are identical to ASCII
        .cdef "AZ", $01
        .cdef "@@", $00

; ---- macros ----
txt     .macro                  ; #txt row, col, colour, "string"
        .word SCR + (\1 * 40) + \2
        .byte \3
        .text \4
        .byte 0
        .endm

setdp   .macro                  ; #setdp address  -> dp
        lda #<(\1)
        sta dp
        lda #>(\1)
        sta dp+1
        .endm

; =====================================================================
        * = $8000
        .word start             ; cold start vector
        .word start             ; warm start (RESTORE key) vector
        .byte $c3,$c2,$cd,$38,$30       ; "CBM80"

start:
        sei
        cld
        ldx #$ff
        txs

        ; memory map: all ROMs on, I/O visible.  Data register BEFORE
        ; direction register, or the cartridge ROM would switch out.
        lda #$37
        sta $01
        lda #$2f
        sta $00

        ; silence every interrupt source
        lda #$7f
        sta $dc0d
        sta $dd0d
        lda $dc0d
        lda $dd0d
        lda #$00
        sta $d01a
        lda #$ff
        sta $d019

        ; RAM vectors used by the KERNAL's IRQ/NMI entry points
        lda #$81                ; IRQ -> KERNAL exit routine $EA81
        sta $0314
        lda #$ea
        sta $0315
        lda #<nmi_handler       ; NMI (RESTORE) -> harmless handler
        sta $0318
        lda #>nmi_handler
        sta $0319

        ; CIA2: VIC bank 0, serial bus idle (same values the KERNAL uses)
        lda #$07
        sta $dd00
        lda #$3f
        sta $dd02
        lda #$00
        sta $dd03

        ; VIC-II: 40-column text, screen $0400, ROM charset (upper case)
        lda #$00
        sta $d015
        sta $d020
        sta $d021
        sta $d418               ; SID volume off
        lda #$08
        sta $d016
        lda #$14
        sta $d018
        lda #$1b
        sta $d011

        ; ------------------------------------------------ warning screen
        jsr clear_screen
        lda #<warn_tab
        sta tp
        lda #>warn_tab
        sta tp+1
        jsr draw_table
        jsr wait_key

        ; ------------------------------------------------ diagnostic screen
        jsr clear_screen
        lda #<main_tab
        sta tp
        lda #>main_tab
        sta tp+1
        jsr draw_table

        lda #0
        sta frames
        sta runs
        sta runs+1
        sta fails
        sta sel
        sta potx
        sta potx+1
        sta poty
        sta poty+1
        lda #$ff
        sta joy
        sta joy+1
        jsr selftest
        jsr show_selftest

main_loop:
wait_ras:
        lda $d012               ; sync to raster line 251 (bottom border)
        cmp #$fb                ; so screen updates are never seen tearing
        bne wait_ras

        jsr read_inputs
        inc frames
        lda frames
        and #$1f                ; self-test about every 0.6 s
        bne no_test
        jsr selftest
        jsr show_selftest
no_test:
        jsr show_switches
        jsr show_pots

leave_ras:
        lda $d012
        cmp #$fb
        beq leave_ras
        jmp main_loop

nmi_handler:                    ; RESTORE key: just acknowledge and return
        pha
        lda $dd0d
        pla
        rti

; =====================================================================
;  read_inputs - sample one paddle port, then both joystick ports
;
;  PA6/PA7 (paddle mux select) are keyboard columns too.  If they were
;  left driven, any key pressed in column 6/7 (SPACE, CTRL, RSHIFT, Q,
;  1, 2 ...) would ghost onto the Port 1 lines.  So they are driven only
;  while the POT values are sampled, then released to inputs BEFORE the
;  joystick lines are read.  The joystick read is purely passive.
; =====================================================================
read_inputs:
        lda #$c0                ; PA6/PA7 outputs = paddle mux select
        sta $dc02
        ldx sel
        lda potsel,x
        sta $dc00
        jsr wait_pot            ; SID needs >512 cycles to sample the POTs
        ldx sel
        lda $d419
        sta potx,x
        lda $d41a
        sta poty,x
        txa
        eor #1                  ; other paddle port next frame
        sta sel

        lda #$00                ; release every line: all inputs
        sta $dc02
        sta $dc03
        jsr settle
        lda $dc01
        sta joy                 ; Port 1
        lda $dc00
        sta joy+1               ; Port 2
        rts

potsel: .byte $40, $80          ; PA6 high = port 1 paddles, PA7 high = port 2 paddles
                                ; (mapping not yet confirmed on real hardware)

wait_pot:                       ; about 2.5 ms
        ldy #2
wp1:    ldx #0
wp2:    dex
        bne wp2
        dey
        bne wp1
        rts

; =====================================================================
;  keyboard: returns A=1 if F1, SPACE or RUN/STOP is pressed, else A=0.
;  A key counts only if its row line goes low when its column is
;  selected AND was high with no column selected, so a joystick fire
;  button (PB4) or a stuck line can't fake a keypress.
; =====================================================================
scan_keys:
        lda #$ff
        sta $dc02               ; PA outputs (columns)
        lda #$00
        sta $dc03               ; PB inputs (rows)
        lda #$ff
        sta $dc00               ; no column selected
        jsr settle
        lda $dc01
        sta tmp                 ; baseline rows
        lda #$fe                ; column 0 -> F1 is row PB4
        sta $dc00
        jsr settle
        lda $dc01
        eor #$ff
        and tmp
        and #$10
        bne sk_yes
        lda #$7f                ; column 7 -> SPACE = PB4, RUN/STOP = PB7
        sta $dc00
        jsr settle
        lda $dc01
        eor #$ff
        and tmp
        and #$90
        bne sk_yes
        lda #$ff
        sta $dc00
        lda #0
        rts
sk_yes:
        lda #$ff
        sta $dc00
        lda #1
        rts

wait_key:                       ; wait for a debounced key press
        lda #0
        sta kcnt
wk_loop:
        jsr scan_keys
        beq wk_none
        inc kcnt
        lda kcnt
        cmp #4
        bcc wk_wait
        rts
wk_none:
        lda #0
        sta kcnt
wk_wait:
        jsr delay_ms
        jmp wk_loop

delay_ms:                       ; about 1 ms
        ldx #200
dm1:    dex
        bne dm1
        rts

settle:                         ; about 40 cycles for line levels to settle
        ldx #8
se1:    dex
        bne se1
        rts

; =====================================================================
;  CIA1 self-test.  res+0..5 = 0 pass / nonzero fail
;    0 DDRA ($DC02) register read-back        1 DDRB ($DC03) read-back
;    2 PA outputs can drive all lines low     3 PB outputs can drive low
;    4 Timer A load, count, underflow, ICR    5 Timer B same
;  Only drives lines LOW (never high) so it is safe with sticks plugged in.
; =====================================================================
selftest:
        ldx #5
        lda #0
stc:    sta res,x
        dex
        bpl stc
        lda #$7f
        sta $dc0d               ; no CIA interrupts
        lda #0
        sta $dc02
        sta $dc03
        sta $dc00               ; output latches low
        sta $dc01

        ; test 0: DDRA read-back
        lda #$55
        sta $dc02
        lda $dc02
        cmp #$55
        bne t0f
        lda #$aa
        sta $dc02
        lda $dc02
        cmp #$aa
        beq t0ok
t0f:    inc res+0
t0ok:   lda #0
        sta $dc02

        ; test 1: DDRB read-back
        lda #$55
        sta $dc03
        lda $dc03
        cmp #$55
        bne t1f
        lda #$aa
        sta $dc03
        lda $dc03
        cmp #$aa
        beq t1ok
t1f:    inc res+1
t1ok:   lda #0
        sta $dc03

        ; test 2: PA pins can be driven low
        lda #$ff
        sta $dc02
        jsr settle
        lda $dc00
        beq t2ok
        inc res+2
t2ok:   lda #0
        sta $dc02

        ; test 3: PB pins can be driven low
        lda #$ff
        sta $dc03
        jsr settle
        lda $dc01
        beq t3ok
        inc res+3
t3ok:   lda #0
        sta $dc03

        ; test 4: timer A
        lda #$00
        sta $dc0e               ; stop
        lda $dc0d               ; clear flags
        lda #$00
        sta $dc04
        lda #$01
        sta $dc05               ; latch = $0100
        lda #$10
        sta $dc0e               ; force load
        lda $dc05
        cmp #$01
        bne t4f
        lda #$09
        sta $dc0e               ; start, one-shot
        jsr wait_640
        lda $dc0d
        and #$01                ; underflow flag set?
        beq t4f
        lda $dc0e
        and #$01                ; one-shot must have stopped itself
        beq t4ok
t4f:    inc res+4
t4ok:

        ; test 5: timer B
        lda #$00
        sta $dc0f
        lda $dc0d
        lda #$00
        sta $dc06
        lda #$01
        sta $dc07
        lda #$10
        sta $dc0f
        lda $dc07
        cmp #$01
        bne t5f
        lda #$09
        sta $dc0f
        jsr wait_640
        lda $dc0d
        and #$02
        beq t5f
        lda $dc0f
        and #$01
        beq t5ok
t5f:    inc res+5
t5ok:

        ; tally
        inc runs
        bne tl1
        inc runs+1
tl1:    ldx #5
        lda #0
tl2:    ora res,x
        dex
        bpl tl2
        cmp #0
        beq tl3
        lda fails
        cmp #$ff
        beq tl3
        inc fails
tl3:    rts                     ; DDRA/DDRB are left as inputs

wait_640:                       ; about 640 cycles (timer needs 257)
        ldx #128
w6:     dex
        bne w6
        rts

; =====================================================================
;  Display routines
; =====================================================================
clear_screen:
        ldx #0
        lda #$20
cs1:    sta SCR,x
        sta SCR+$100,x
        sta SCR+$200,x
        sta SCR+$2e8,x
        inx
        bne cs1
        lda #C_LGREY
cs2:    sta COLRAM,x
        sta COLRAM+$100,x
        sta COLRAM+$200,x
        sta COLRAM+$2e8,x
        inx
        bne cs2
        rts

; draw_table: tp -> entries of  word screen_addr, byte colour, text, 0
;             ends with a word whose high byte is 0
draw_table:
dt_next:
        ldy #1
        lda (tp),y
        beq dt_done
        sta dp+1
        clc
        adc #>(COLRAM - SCR)
        sta cp+1
        dey
        lda (tp),y
        sta dp
        sta cp
        ldy #2
        lda (tp),y
        sta tcol
        lda tp
        clc
        adc #3
        sta tp
        bcc dt_nc
        inc tp+1
dt_nc:  ldy #0
dt_chr: lda (tp),y
        beq dt_eos
        sta (dp),y
        lda tcol
        sta (cp),y
        iny
        bne dt_chr
dt_eos: tya
        sec
        adc tp
        sta tp
        bcc dt_next
        inc tp+1
        jmp dt_next
dt_done:
        rts

; puthex: A = value, dp = screen address -> two hex digits
puthex:
        pha
        lsr
        lsr
        lsr
        lsr
        tay
        lda hexchr,y
        ldy #0
        sta (dp),y
        pla
        and #$0f
        tay
        lda hexchr,y
        ldy #1
        sta (dp),y
        rts

hexchr: .byte $30,$31,$32,$33,$34,$35,$36,$37,$38,$39,$01,$02,$03,$04,$05,$06

; show_switches: 10 ON/OFF cells + raw port bytes
show_switches:
        ldx #9
ss_loop:
        lda cell_lo,x
        sta dp
        sta cp
        lda cell_hi,x
        sta dp+1
        clc
        adc #>(COLRAM - SCR)
        sta cp+1
        ldy cell_src,x
        lda joy,y
        and cell_mask,x
        bne ss_off
        ldy #2                  ; closed -> reverse-video " ON" in light green
ss_on1: lda txt_on,y
        sta (dp),y
        lda #C_LGREEN
        sta (cp),y
        dey
        bpl ss_on1
        bmi ss_next
ss_off: ldy #2                  ; open -> dim "OFF"
ss_off1:lda txt_off,y
        sta (dp),y
        lda #C_DGREY
        sta (cp),y
        dey
        bpl ss_off1
ss_next:
        dex
        bpl ss_loop
        #setdp SCR + 2*40 + 31
        lda joy
        jsr puthex
        #setdp SCR + 9*40 + 31
        lda joy+1
        jsr puthex
        rts

show_pots:
        #setdp SCR + 17*40 + 15
        lda potx
        jsr puthex
        #setdp SCR + 17*40 + 26
        lda poty
        jsr puthex
        #setdp SCR + 18*40 + 15
        lda potx+1
        jsr puthex
        #setdp SCR + 18*40 + 26
        lda poty+1
        jsr puthex
        rts

show_selftest:
        ldx #5
st_loop:
        lda res_lo,x
        sta dp
        sta cp
        lda res_hi,x
        sta dp+1
        clc
        adc #>(COLRAM - SCR)
        sta cp+1
        lda res,x
        bne st_fail
        ldy #3
st_p1:  lda txt_pass,y
        sta (dp),y
        lda #C_GREEN
        sta (cp),y
        dey
        bpl st_p1
        bmi st_next
st_fail:ldy #3
st_f1:  lda txt_fail,y
        sta (dp),y
        lda #C_LRED
        sta (cp),y
        dey
        bpl st_f1
st_next:
        dex
        bpl st_loop
        #setdp SCR + 20*40 + 22
        lda runs+1
        jsr puthex
        #setdp SCR + 20*40 + 24
        lda runs
        jsr puthex
        #setdp SCR + 20*40 + 35
        lda fails
        jsr puthex
        rts

txt_on:   .byte $a0,$8f,$8e             ; reverse " ON"
txt_off:  .byte $0f,$06,$06             ; "OFF"
txt_pass: .byte $10,$01,$13,$13         ; "PASS"
txt_fail: .byte $86,$81,$89,$8c         ; reverse "FAIL"

cell_lo:
        .for r = 4, r < 9, r += 1
        .byte <(SCR + r*40 + 34)
        .next
        .for r = 10, r < 15, r += 1
        .byte <(SCR + r*40 + 34)
        .next
cell_hi:
        .for r = 4, r < 9, r += 1
        .byte >(SCR + r*40 + 34)
        .next
        .for r = 10, r < 15, r += 1
        .byte >(SCR + r*40 + 34)
        .next
cell_src:  .byte 0,0,0,0,0,1,1,1,1,1    ; index into joy[]: 0 = port 1, 1 = port 2
cell_mask: .byte 1,2,4,8,16,1,2,4,8,16

res_lo: .byte <(SCR+21*40+5), <(SCR+21*40+15), <(SCR+21*40+25), <(SCR+21*40+35), <(SCR+22*40+5), <(SCR+22*40+15)
res_hi: .byte >(SCR+21*40+5), >(SCR+21*40+15), >(SCR+21*40+25), >(SCR+21*40+35), >(SCR+22*40+5), >(SCR+22*40+15)

; =====================================================================
;  Screen text
; =====================================================================
warn_tab:
        #txt 1, 5, C_YELLOW, "C64 JOYSTICK / CIA1 DIAGNOSTIC"
        #txt 3, 12, C_LRED, "*** WARNING ***"
        #txt 5, 3, C_WHITE, "DO NOT PLUG IN OR UNPLUG JOYSTICKS"
        #txt 6, 3, C_WHITE, "WHILE THE COMPUTER IS POWERED ON!"
        #txt 8, 2, C_LGREY, "STATIC DISCHARGE CAN DAMAGE THE CIA"
        #txt 9, 1, C_LGREY, "CHIPS CONNECTED TO THE CONTROL PORTS."
        #txt 11, 3, C_CYAN, "TO CHANGE JOYSTICK CONNECTIONS:"
        #txt 13, 3, C_WHITE, "1. POWER THE COMPUTER OFF."
        #txt 14, 3, C_WHITE, "2. CHANGE JOYSTICK PLUGS AS NEEDED."
        #txt 15, 3, C_WHITE, "3. POWER THE COMPUTER BACK ON."
        #txt 18, 4, C_LGREEN, "PRESS F1 (OR SPACE) TO CONTINUE"
        #txt 20, 9, C_MGREY, "(RUN/STOP ALSO WORKS)"
        #txt 24, 2, C_DGREY, "JOYDIAG V1.0  BY FAUST ENTERPRISES"
        .word 0

main_tab:
        #txt 0, 4, C_YELLOW, "C64 JOYSTICK / CIA1 DIAGNOSTIC"
        #txt 1, 2, C_MGREY, "ON = SWITCH CLOSED (LINE PULLED LOW)"
        #txt 2, 0, C_CYAN, "PORT 1 - CIA1 PORT B  $DC01 = $FF"
        #txt 3, 0, C_MGREY, "SWITCH  CONN    LINE CHIP PIN     STATE"
        #txt 4, 0, C_WHITE, "UP      PIN 1   PB0  U1 PIN 10"
        #txt 5, 0, C_WHITE, "DOWN    PIN 2   PB1  U1 PIN 11"
        #txt 6, 0, C_WHITE, "LEFT    PIN 3   PB2  U1 PIN 12"
        #txt 7, 0, C_WHITE, "RIGHT   PIN 4   PB3  U1 PIN 13"
        #txt 8, 0, C_WHITE, "FIRE    PIN 6   PB4  U1 PIN 14"
        #txt 9, 0, C_CYAN, "PORT 2 - CIA1 PORT A  $DC00 = $FF"
        #txt 10, 0, C_WHITE, "UP      PIN 1   PA0  U1 PIN 2"
        #txt 11, 0, C_WHITE, "DOWN    PIN 2   PA1  U1 PIN 3"
        #txt 12, 0, C_WHITE, "LEFT    PIN 3   PA2  U1 PIN 4"
        #txt 13, 0, C_WHITE, "RIGHT   PIN 4   PA3  U1 PIN 5"
        #txt 14, 0, C_WHITE, "FIRE    PIN 6   PA4  U1 PIN 6"
        #txt 16, 0, C_CYAN, "PADDLE POT (SID): X=PIN 9  Y=PIN 5"
        #txt 17, 0, C_WHITE, "PORT 1  POT X $FF"
        #txt 17, 19, C_WHITE, "POT Y $FF"
        #txt 18, 0, C_WHITE, "PORT 2  POT X $FF"
        #txt 18, 19, C_WHITE, "POT Y $FF"
        #txt 20, 0, C_CYAN, "CIA1 SELF-TEST  RUNS:$0000  FAILS:$00"
        #txt 21, 0, C_LGREY, "DDRA:"
        #txt 21, 10, C_LGREY, "DDRB:"
        #txt 21, 20, C_LGREY, "OUTA:"
        #txt 21, 30, C_LGREY, "OUTB:"
        #txt 22, 0, C_LGREY, "TMRA:"
        #txt 22, 10, C_LGREY, "TMRB:"
        #txt 23, 0, C_YELLOW, "ON WITH NOTHING PLUGGED IN = STUCK LINE"
        #txt 24, 0, C_MGREY, "HELD KEYS CAN GHOST SWITCHES (NORMAL)"
        .word 0
