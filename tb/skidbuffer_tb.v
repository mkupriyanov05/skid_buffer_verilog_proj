`timescale 1ns/1ps

// ============================================================================
// Самопроверяющийся тестбенч для skidbuffer
//
// Что проверяется (автоматически, без просмотра волн):
//   1. Порядок и целостность данных: слова выходят в том же порядке, что вошли,
//      без потерь и без дублей (scoreboard).
//   2. Правило AXI Stream: если m_valid=1 и m_ready=0, то в следующем такте
//      m_valid остаётся 1 и m_data не меняется.
//   3. Нет X/Z на s_ready и m_valid, нет X на m_data при m_valid=1.
//   4. Нет взаимной блокировки: s_ready не может долго быть 0, пока m_ready=1.
//   5. После опустошения (drain): s_ready=1, m_valid=0, skid пуст,
//      число принятых слов = числу выданных.
//   6. Пропускная способность (только предупреждение WARN, не ошибка).
//
// Сценарии:
//   - простой, одиночное слово, поток 100%/100%
//   - остановка приёмника на 1..8 тактов при непрерывном источнике
//   - остановка приёмника на 1 такт при МОЛЧАЩЕМ источнике
//   - ИСЧЕРПЫВАЮЩИЙ перебор: все комбинации "источник шлёт / молчит" и
//     "приёмник готов / занят" на EXH_LEN тактов подряд
//   - случайные потоки со всеми парами вероятностей
//   - пачки: длинные остановки приёмника и пачки источника
//
// Стимулы подаются по negedge, проверки делаются по posedge (гонок нет).
//
// У модуля нет reset, поэтому регистры DUT обнуляются иерархическими
// присваиваниями в начале (INIT_DUT = 1). Если добавишь reset в модуль,
// поставь INIT_DUT = 0 и подай reset сам.
//
// Запуск (PowerShell):
//   iverilog -g2005 -o sim/skid_tb.vvp src/skidbuffer.v tb/skidbuffer_tb.v; if ($?) { vvp sim/skid_tb.vvp }
// ============================================================================

module skidbuffer_tb;

    parameter DATASIZE     = 32;
    parameter INIT_DUT     = 0;    // 1: обнулить регистры DUT иерархически
    parameter EXH_LEN      = 7;    // длина исчерпывающего перебора, тактов
    parameter STUCK_LIMIT  = 3;    // макс. тактов подряд: m_ready=1 и s_ready=0
    parameter MAX_ERR_PRINT = 20;

    // ------------------------------------------------------------------ DUT
    reg                 clk = 1'b0;
    always #5 clk = ~clk;

    reg                 rst = 1'b0;

    reg  [DATASIZE-1:0] s_data;
    reg                 s_valid;
    wire                s_ready;
    wire [DATASIZE-1:0] m_data;
    wire                m_valid;
    reg                 m_ready;

    skidbuffer #(.DATASIZE(DATASIZE)) dut (
        .s_data (s_data),
        .s_ready(s_ready),
        .s_valid(s_valid),
        .m_data (m_data),
        .m_ready(m_ready),
        .m_valid(m_valid),
        .clk    (clk),
        .rst    (rst)
    );

    // ------------------------------------------------------- глобальное
    integer errors = 0;
    integer cyc    = 0;
    reg     dead   = 1'b0;      // DUT завис, продолжать бессмысленно
    reg     chk_en = 1'b0;
    reg [8*40-1:0] tname = "init";

    // управление источником и приёмником
    integer src_prob  = 0;      // вероятность (0..100) выдать слово в такт
    integer snk_prob  = 100;    // вероятность (0..100) m_ready=1 в такт
    integer src_quota = 0;      // сколько слов ещё можно выдать
    reg     pat_mode  = 1'b0;   // 1: первые EXH_LEN тактов идут по шаблонам
    reg [EXH_LEN-1:0] src_pat = 0;   // бит=1: источник шлёт слово
    reg [EXH_LEN-1:0] snk_pat = 0;   // бит=1: m_ready=1
    integer pi = 0;             // номер такта внутри теста

    // scoreboard
    reg [DATASIZE-1:0] next_word = 1;   // следующее слово источника
    reg [DATASIZE-1:0] exp_out   = 1;   // какое слово ждём на выходе
    integer in_cnt  = 0;                // принято со входа
    integer out_cnt = 0;                // ушло на выход
    reg     in_acc  = 1'b0;             // на последнем posedge вход принял слово

    integer seed = 32'h1234_5678;

    // ------------------------------------------------------------ утилиты
    function rnd_hit(input integer prob);
        integer r;
        begin
            r = $random(seed);
            rnd_hit = ((r & 32'h7FFF_FFFF) % 100) < prob;
        end
    endfunction

    function integer rnd_range(input integer lo, input integer hi);
        integer r;
        begin
            r = $random(seed);
            rnd_range = lo + ((r & 32'h7FFF_FFFF) % (hi - lo + 1));
        end
    endfunction

    function integer prob_of(input integer idx);
        begin
            case (idx)
                0: prob_of = 10;
                1: prob_of = 30;
                2: prob_of = 50;
                3: prob_of = 70;
                4: prob_of = 90;
                default: prob_of = 100;
            endcase
        end
    endfunction

    task err(input [8*70-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= MAX_ERR_PRINT)
                $display("[%0t] ERROR (%0s): %0s", $time, tname, msg);
        end
    endtask

    // ждать n тактов; возврат через 1 нс после posedge
    // (все выходы DUT уже обновились, negedge ещё не наступил)
    task run(input integer n);
        begin
            repeat (n) @(posedge clk);
            #1;
        end
    endtask

    task new_test(input [8*40-1:0] name);
        begin
            tname     = name;
            pat_mode  = 1'b0;
            pi        = 0;
            src_prob  = 100;
            snk_prob  = 100;
            src_quota = 0;
        end
    endtask

    task finish_sim;
        begin
            $display("------------------------------------------------");
            if (errors == 0)
                $display("ALL TESTS PASSED (%0d cycles)", cyc);
            else
                $display("FAILED: %0d error(s)", errors);
            $finish;
        end
    endtask

    // Остановить источник, включить приёмник, дождаться пока всё выйдет,
    // проверить итоговое состояние, сбросить счётчики scoreboard.
    task drain;
        integer t;
        begin
            src_quota = 0;
            pat_mode  = 1'b0;
            snk_prob  = 100;
            t = 0;
            while ((s_valid !== 1'b0 || in_cnt != out_cnt) && t < 100) begin
                run(1);
                t = t + 1;
            end
            if (t >= 100) begin
                err("DRAIN TIMEOUT: word not accepted or not delivered (deadlock?)");
                dead = 1'b1;
            end
            run(4);   // запас: вылезут лишние/дублированные слова, если есть
            if (!dead) begin
                if (in_cnt != out_cnt)
                    err("in_cnt != out_cnt after drain (word lost or duplicated)");
                if (m_valid !== 1'b0)
                    err("m_valid still 1 after drain (phantom word)");
                if (dut.skid_valid !== 1'b0)
                    err("skid_valid still 1 after drain");
                if (s_ready !== 1'b1)
                    err("s_ready is not 1 after drain");
                exp_out = next_word;   // ресинхронизация, чтобы ошибки не тянулись
                in_cnt  = 0;
                out_cnt = 0;
            end
        end
    endtask

    task end_test;
        begin
            drain;
            if (dead) finish_sim;
        end
    endtask

    // ---------------------------------------------------------- драйвер
    // Источник: слово и s_valid держатся, пока слово не принято (правило AXI).
    // Когда s_valid=0, на s_data подаётся мусор, чтобы поймать защёлкивание
    // данных без valid.
    always @(negedge clk) begin : driver
        reg src_go;
        reg snk_go;
        if (pat_mode && pi < EXH_LEN) begin
            src_go = src_pat[pi];
            snk_go = snk_pat[pi];
        end else begin
            src_go = rnd_hit(src_prob);
            snk_go = rnd_hit(snk_prob);
        end
        pi      = pi + 1;
        m_ready = snk_go;

        if (s_valid === 1'b0 || in_acc) begin     // слот источника свободен
            if (src_go && src_quota > 0) begin
                s_valid   = 1'b1;
                s_data    = next_word;
                next_word = next_word + 1'b1;
                src_quota = src_quota - 1;
            end else begin
                s_valid = 1'b0;
                s_data  = 32'hDEAD_BEEF;
            end
        end
    end

    // ---------------------------------------------------------- монитор
    reg                prev_stall = 1'b0;
    reg [DATASIZE-1:0] prev_data  = 0;
    integer            stuck      = 0;
    reg                out_acc;

    always @(posedge clk) begin
        cyc = cyc + 1;

        // были ли передачи на этом фронте (значения ДО обновления DUT)
        in_acc  = (s_valid === 1'b1) && (s_ready === 1'b1);
        out_acc = (m_valid === 1'b1) && (m_ready === 1'b1);

        if (chk_en) begin
            // 3. X/Z
            if (s_ready !== 1'b0 && s_ready !== 1'b1)
                err("s_ready is X/Z");
            if (m_valid !== 1'b0 && m_valid !== 1'b1)
                err("m_valid is X/Z");
            if (m_valid === 1'b1 && ((^m_data) === 1'bx))
                err("m_data has X while m_valid=1");

            // 2. выход, который не приняли, обязан держаться
            if (prev_stall) begin
                if (m_valid !== 1'b1)
                    err("m_valid dropped while m_ready was 0 (word lost)");
                else if (m_data !== prev_data)
                    err("m_data changed while m_valid=1 and m_ready=0");
            end
            prev_stall = (m_valid === 1'b1) && (m_ready === 1'b0);
            prev_data  = m_data;

            // 1. scoreboard
            if (in_acc)
                in_cnt = in_cnt + 1;
            if (out_acc) begin
                if (m_data !== exp_out) begin
                    err("wrong word on output (lost, duplicated or reordered)");
                    if (errors <= MAX_ERR_PRINT)
                        $display("          expected %0h, got %0h", exp_out, m_data);
                end
                exp_out = exp_out + 1'b1;
                out_cnt = out_cnt + 1;
            end
            if (out_cnt > in_cnt)
                err("more words out than in (phantom or duplicated word)");

            // 4. взаимная блокировка
            if (m_ready === 1'b1 && s_ready === 1'b0)
                stuck = stuck + 1;
            else
                stuck = 0;
            if (stuck == STUCK_LIMIT)
                err("s_ready stuck at 0 while m_ready=1 (deadlock)");
        end
    end

    // ------------------------------------------------------------ тесты
    integer a, b, si, ki, i, n, t0, err0;

    initial begin
        $dumpfile("sim/wave.vcd");
        $dumpvars(0, skidbuffer_tb);

        s_valid = 1'b0;
        s_data  = 32'hDEAD_BEEF;
        m_ready = 1'b1;

        if (INIT_DUT) begin
            dut.s_ready    = 1'b1;
            dut.m_valid    = 1'b0;
            dut.skid_valid = 1'b0;
        end

        rst <= 1'b1;
        repeat(1) @(posedge clk);
        rst <= 1'b0;

        run(3);
        chk_en = 1'b1;

        // ---- 1. простой: ничего не происходит, приёмник мигает
        new_test("idle, sink toggles");
        src_prob = 0;
        snk_prob = 50;
        run(30);
        end_test;

        // ---- 2. одно слово
        new_test("single word");
        src_quota = 1;
        run(5);
        end_test;

        // ---- 3. пропускная способность 100% / 100%
        new_test("throughput 100/100");
        src_quota = 100;
        t0 = cyc;
        while (in_cnt < 100 && (cyc - t0) < 300) run(1);
        $display("INFO: 100 words accepted in %0d cycles (ideal: ~100)", cyc - t0);
        if ((cyc - t0) > 104)
            $display("WARN: throughput below 1 word/cycle");
        end_test;

        // ---- 4. приёмник занят 1 такт, источник МОЛЧИТ
        new_test("sink busy 1 cycle, source silent");
        src_prob = 0;
        snk_prob = 0;
        run(1);
        snk_prob = 100;
        run(3);
        src_prob  = 100;
        src_quota = 5;
        run(10);
        end_test;

        // ---- 5. приёмник занят N тактов, источник шлёт без пауз
        for (n = 1; n <= 8; n = n + 1) begin
            new_test("sink busy N cycles, full-rate source");
            src_quota = 1000;
            run(5);
            snk_prob = 0;
            run(n);
            snk_prob = 100;
            run(6);
            end_test;
        end

        // ---- 6. приёмник занят N тактов, источник молчит, потом шлёт
        for (n = 1; n <= 8; n = n + 1) begin
            new_test("sink busy N cycles, source silent then sends");
            src_prob = 0;
            snk_prob = 0;
            run(n);
            src_prob  = 100;
            src_quota = 6;
            run(1);
            snk_prob = 100;
            run(8);
            end_test;
        end

        // ---- 7. ИСЧЕРПЫВАЮЩИЙ перебор на EXH_LEN тактов
        //         src_pat/snk_pat: бит 0 (крайний правый) = первый такт
        new_test("exhaustive");
        err0 = errors;
        for (a = 0; a < (1 << EXH_LEN) && errors == err0 && !dead; a = a + 1) begin
            for (b = 0; b < (1 << EXH_LEN) && errors == err0 && !dead; b = b + 1) begin
                src_pat   = a;
                snk_pat   = b;
                pat_mode  = 1'b1;
                pi        = 0;
                src_prob  = 0;
                snk_prob  = 100;
                src_quota = 1000;
                run(EXH_LEN);
                drain;
                if (errors != err0 || dead)
                    $display("EXHAUSTIVE: first failing case: src_pat=%b sink_pat=%b (rightmost bit = first cycle; 1 = source sends / m_ready=1)",
                             src_pat, snk_pat);
            end
        end
        if (dead) finish_sim;

        // ---- 8. случайные потоки, все пары вероятностей
        new_test("random sweep");
        err0 = errors;
        for (si = 0; si < 6 && errors == err0 && !dead; si = si + 1) begin
            for (ki = 0; ki < 6 && errors == err0 && !dead; ki = ki + 1) begin
                src_prob  = prob_of(si);
                snk_prob  = prob_of(ki);
                src_quota = 500;
                t0 = cyc;
                while (src_quota > 0 && (cyc - t0) < 20000) run(1);
                drain;
                if (errors != err0 || dead)
                    $display("RANDOM SWEEP: failing case: src_prob=%0d snk_prob=%0d",
                             prob_of(si), prob_of(ki));
            end
        end
        if (dead) finish_sim;

        // ---- 9. длинные остановки приёмника (пачки)
        new_test("bursty sink");
        src_prob  = 80;
        src_quota = 3000;
        for (i = 0; i < 200; i = i + 1) begin
            snk_prob = 0;
            run(rnd_range(1, 8));
            snk_prob = 100;
            run(rnd_range(1, 8));
        end
        end_test;

        // ---- 10. пачки источника при случайном приёмнике
        new_test("bursty source");
        snk_prob  = 50;
        src_quota = 3000;
        for (i = 0; i < 200; i = i + 1) begin
            src_prob = 0;
            run(rnd_range(1, 8));
            src_prob = 100;
            run(rnd_range(1, 8));
        end
        end_test;

        finish_sim;
    end

    // защита от бесконечной симуляции
    initial begin
        #200_000_000;
        $display("GLOBAL TIMEOUT");
        $finish;
    end

endmodule