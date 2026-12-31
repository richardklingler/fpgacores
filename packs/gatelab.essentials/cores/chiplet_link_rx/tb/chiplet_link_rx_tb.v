// Testbench for chiplet_link_rx (with chiplet_link_tx as the sender): word streams through
// tx → wires → rx at several widths, lane counts and clock ratios, with faults planted on the wires.
// Each case knows what the receiver must report. Prints PASS, or a FAIL line per broken case.
`timescale 1ns / 1ps
`define COMMA ,

// One link with its own clocks and a fault on its wires:
//   FAULT 0 none · 1 lanes 0 and 1 swapped · 2 all lanes reversed · 3 one bit flipped once
//         4 ready held high (the sender never waits) · 5 the link's clock dead from the start
//         6 the link's clock dies half way
//         7 the receiver is reset while the sender is held in its reset (its clock stopped) and
//           words wait in the FIFO: afterwards the FIFO must be empty and the link down
//         8 lanes 0 and 1 swapped while words flow · 9 the last lane stuck low while words flow
//         10 the last lane stuck high while words flow
//         11 ringing on the clock wire: after each of its edges it bounces back for one of the
//            receiver's clocks (what a fast board sees on a jumper wire), and a short glitch on
//            valid and the last lane where the receiver takes them
module chiplet_link_case #(
    parameter WIDTH = 32,
    parameter LANES = 4,
    parameter REVERSAL = 1,
    parameter DEPTH_LOG2 = 4,
    parameter RETRAIN = 256,
    parameter FAULT = 0,
    parameter WORDS = 120,
    parameter TAKE_EVERY = 1,           // the consumer takes a word every n-th clock
    parameter TX_HALF = 5.0,
    parameter RX_HALF = 3.65,
    parameter TIMEOUT = 256,
    parameter DIVIDE = 1,               // the sender's: the link's clock is its clk / (2 * DIVIDE)
    parameter OVERSAMPLE = 0
) (
    output reg     done = 1'b0,
    output reg signed [31:0] got, missing, corrupt, errors,
    output wire    link_up, lane_error, reversed
);
    reg tx_clk = 0, rx_clk = 0, tx_rst_n = 0, rx_rst_n = 0;
    always #(TX_HALF) tx_clk = ~tx_clk;
    always #(RX_HALF) rx_clk = ~rx_clk;

    // Word n: something different in every bit position (no palindromes, no repeats).
    function [WIDTH-1:0] pattern(input integer n);
        reg [127:0] x;
        reg [31:0]  y;
        begin
            y = 32'h9E3779B9 * (n + 1) ^ (32'hA5A5F00D >> (n % 7));
            x = {4{y}};
            pattern = x[WIDTH-1:0] ^ n;
        end
    endfunction

    reg  [WIDTH-1:0] s_data = 0;
    reg              s_valid = 0;
    wire             s_ready, t_clk, t_valid, r_ready;
    wire [LANES-1:0] t_data;
    integer          sent = 0;

    chiplet_link_tx #(.WIDTH(WIDTH), .LANES(LANES), .RETRAIN(RETRAIN), .DIVIDE(DIVIDE)) tx (
        .clk(tx_clk), .rst_n(tx_rst_n), .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .link_clk(t_clk), .link_valid(t_valid), .link_data(t_data),
        .link_ready(FAULT == 4 ? 1'b1 : r_ready));

    always @(posedge tx_clk) begin
        if (tx_rst_n && (!s_valid || s_ready)) begin
            if (sent < WORDS) begin s_data <= pattern(sent); s_valid <= 1'b1; sent <= sent + 1; end
            else s_valid <= 1'b0;
        end
    end

    // The wires between the two ends, with the planted fault and a little delay.
    reg              flip = 0, late = 0;
    reg              clock_dead = (FAULT == 5);
    reg  [LANES-1:0] w_data;
    integer i;
    always @* begin
        for (i = 0; i < LANES; i = i + 1)
            w_data[i] = FAULT == 2 ? t_data[LANES - 1 - i]
                      : (FAULT == 1 || (FAULT == 8 && late)) && LANES > 1 && i < 2 ? t_data[1 - i] : t_data[i];
        if (flip) w_data[LANES - 1] = ~w_data[LANES - 1];
        if (FAULT == 9 && late) w_data[LANES - 1] = 1'b0;
        if (FAULT == 10 && late) w_data[LANES - 1] = 1'b1;
    end
    reg              ring = 0;
    always @(t_clk) if (FAULT == 11) begin
        #(2.6 * RX_HALF) ring = 1;
        #(2.0 * RX_HALF) ring = 0;
    end
    reg              spike = 0;
    always @(posedge t_clk) if (FAULT == 11) begin
        #(7.2 * RX_HALF) spike = 1;
        #(3.6 * RX_HALF) spike = 0;
    end
    wire #1 w_clk = clock_dead ? 1'b0 : t_clk ^ ring;
    wire #1 w_valid = t_valid ^ spike;
    wire [LANES-1:0] #1 w_bits = w_data ^ {spike, {(LANES-1){1'b0}}};

    wire [WIDTH-1:0] m_data;
    wire             m_valid, error;
    reg              m_ready = 0;

    chiplet_link_rx #(.WIDTH(WIDTH), .LANES(LANES), .REVERSAL(REVERSAL), .DEPTH_LOG2(DEPTH_LOG2), .TIMEOUT(TIMEOUT),
                      .OVERSAMPLE(OVERSAMPLE)) rx (
        .clk(rx_clk), .rst_n(rx_rst_n), .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready),
        .link_up(link_up), .lane_error(lane_error), .reversed(reversed), .error(error),
        .link_clk(w_clk), .link_valid(w_valid), .link_data(w_bits), .link_ready(r_ready));

    // The consumer: words must arrive in order; a gap is a missing word, anything else corrupt.
    integer next = 0, phase = 0, n;
    reg     found, hold = 1'b0, asleep = 1'b0;
    initial begin got = 0; missing = 0; corrupt = 0; errors = 0; end
    always @(posedge rx_clk) begin
        phase <= (phase + 1) % TAKE_EVERY;
        m_ready <= ((phase + 1) % TAKE_EVERY) == 0 && !hold;
        if (error === 1'b1) errors = errors + 1;
        if (rx_rst_n && m_valid === 1'bx) corrupt = corrupt + 1;   // undefined after the reset: never
        if (m_valid === 1'b1 && m_ready) begin
            found = 0;
            for (n = next; n < WORDS && n < next + 64 && !found; n = n + 1)
                if (m_data === pattern(n)) begin
                    found = 1; missing = missing + (n - next); next = n + 1; got = got + 1;
                end
            if (!found) corrupt = corrupt + 1;
        end
    end

    // One flipped bit on the last lane for one beat, once, while frames are flowing.
    initial if (FAULT == 3) begin
        wait (got >= 20);
        @(negedge t_clk); flip = 1;
        @(negedge t_clk); flip = 0;
    end

    initial begin
        // The receiving end leaves its reset later than the sending one.
        #100 tx_rst_n = 1;
        #333 rx_rst_n = 1;
        if (FAULT == 6) begin wait (got >= WORDS / 2); clock_dead = 1; end
        if (FAULT >= 8) begin wait (got >= 30); late = 1; end
        if (FAULT == 7) begin
            wait (got >= 30);
            @(posedge rx_clk) hold = 1'b1;          // the consumer stops: words pile up
            #3000 tx_rst_n = 0;                     // the sender goes to sleep, its clock low
            #500 rx_rst_n = 0;
            #500 rx_rst_n = 1;
            #3000 asleep = 1'b1;
            if (m_valid !== 1'b0 || link_up !== 1'b0) corrupt = corrupt + 1;
            done = 1'b1;
        end
    end

    // A fault under way must be reported at the sender's next training pattern: the first gap
    // between frames after it, not the second.
    integer gaps = 0;
    always @(negedge t_valid) if (late) gaps = gaps + 1;
    always @(posedge lane_error) if (late && gaps > 1) begin
        $display("FAIL: a lane fault under way was found at the sender's training pattern %0d, not its first", gaps);
        corrupt = corrupt + 1;
    end

    // Done when everything arrived, or nothing has moved for a long time.
    integer idle = 0, last_got = -1;
    always @(posedge rx_clk) if (!done && FAULT != 7) begin
        idle = got == last_got ? idle + 1 : 0;
        last_got = got;
        if ((got + missing == WORDS && idle > 600) || idle > 12000) begin
            if (got + missing < WORDS) missing = WORDS - got;
            done = 1'b1;
        end
    end
endmodule

module chiplet_link_rx_tb;
    integer failures = 0;

    // check: what the case must have ended with. -1 = any value.
    task check(input [8*28-1:0] name, input integer got, missing, corrupt, errors,
               input link_up, lane_error, reversed,
               input integer want_got, want_errors, input integer want_up, want_lane_error, want_reversed);
        begin
            if (corrupt != 0 || (want_got >= 0 && (got != want_got || got + missing != 120))
                || (want_errors == -2 ? errors == 0 : want_errors >= 0 && errors != want_errors)
                || link_up !== want_up[0] || lane_error !== want_lane_error[0]
                || (want_reversed >= 0 && reversed !== want_reversed[0])) begin
                $display("FAIL: %0s: %0d words, %0d missing, %0d corrupt, %0d errors, link_up %b, lane_error %b, reversed %b",
                         name, got, missing, corrupt, errors, link_up, lane_error, reversed);
                failures = failures + 1;
            end
        end
    endtask

`define CASE(tag, params) \
    wire tag``_done, tag``_up, tag``_bad, tag``_rev; wire signed [31:0] tag``_got, tag``_missing, tag``_corrupt, tag``_errors; \
    chiplet_link_case #(params) tag (.done(tag``_done), .got(tag``_got), .missing(tag``_missing), .corrupt(tag``_corrupt), \
        .errors(tag``_errors), .link_up(tag``_up), .lane_error(tag``_bad), .reversed(tag``_rev));
`define CHECK(tag, name, want_got, want_errors, want_up, want_bad, want_rev) \
    check(name, tag``_got, tag``_missing, tag``_corrupt, tag``_errors, tag``_up, tag``_bad, tag``_rev, want_got, want_errors, want_up, want_bad, want_rev);

    `CASE(plain, .LANES(4))
    `CASE(one_lane, .LANES(1))
    `CASE(three_lanes, .LANES(3))
    `CASE(one_beat, .LANES(40))
    `CASE(narrow, .WIDTH(1) `COMMA .LANES(2))
    `CASE(slow_taker, .LANES(40) `COMMA .TAKE_EVERY(37))
    `CASE(small_fifo, .LANES(4) `COMMA .DEPTH_LOG2(3) `COMMA .TAKE_EVERY(37))
    `CASE(fast_sender, .LANES(40) `COMMA .TX_HALF(1.3) `COMMA .RX_HALF(6.1))
    `CASE(slow_sender, .TX_HALF(40.0) `COMMA .RX_HALF(1.7) `COMMA .TIMEOUT(4096))
    `CASE(turned, .FAULT(2))
    `CASE(turned_refused, .FAULT(2) `COMMA .REVERSAL(0))
    `CASE(swapped, .FAULT(1))
    `CASE(bit_error, .FAULT(3))
    `CASE(no_waiting, .FAULT(4) `COMMA .TAKE_EVERY(37))
    `CASE(dead_clock, .FAULT(5))
    `CASE(dying_clock, .FAULT(6))
    `CASE(reset_asleep, .FAULT(7))
    `CASE(retrain_often, .LANES(40) `COMMA .RETRAIN(3))
    `CASE(late_swap, .FAULT(8) `COMMA .RETRAIN(16) `COMMA .WORDS(100000))
    `CASE(late_low, .FAULT(9) `COMMA .RETRAIN(16) `COMMA .WORDS(100000))
    `CASE(late_high, .FAULT(10) `COMMA .RETRAIN(16) `COMMA .WORDS(100000))
    // The wires sampled with the receiver's clock: a slowed link, at 4.3, 13.7 and 3.3 of its clocks a beat.
    `CASE(over, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7))
    `CASE(over_slow, .OVERSAMPLE(1) `COMMA .DIVIDE(5) `COMMA .LANES(2) `COMMA .WIDTH(16))
    `CASE(over_tight, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(6.0) `COMMA .LANES(40))
    `CASE(over_taker, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .TAKE_EVERY(37) `COMMA .DEPTH_LOG2(3))
    `CASE(over_swapped, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .FAULT(1))
    `CASE(over_bit_error, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .FAULT(3))
    `CASE(over_dying, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .FAULT(6))
    `CASE(over_asleep, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .FAULT(7))
    `CASE(over_late_low, .OVERSAMPLE(1) `COMMA .DIVIDE(2) `COMMA .RX_HALF(4.7) `COMMA .LANES(2) `COMMA .REVERSAL(0) `COMMA .FAULT(9) `COMMA .RETRAIN(16) `COMMA .WORDS(100000))
    // A glitch filter: a wire changes only after 2 or 3 equal samples (4.3, 3.0 and 8.5 clocks a half beat).
    `CASE(filt, .OVERSAMPLE(3) `COMMA .DIVIDE(2) `COMMA .RX_HALF(2.3))
    `CASE(filt_two, .OVERSAMPLE(2) `COMMA .DIVIDE(2) `COMMA .RX_HALF(3.3) `COMMA .LANES(2))
    `CASE(filt_taker, .OVERSAMPLE(3) `COMMA .DIVIDE(2) `COMMA .RX_HALF(2.3) `COMMA .TAKE_EVERY(37) `COMMA .DEPTH_LOG2(3))
    `CASE(filt_swapped, .OVERSAMPLE(3) `COMMA .DIVIDE(2) `COMMA .RX_HALF(2.3) `COMMA .FAULT(1))
    `CASE(filt_bit_error, .OVERSAMPLE(3) `COMMA .DIVIDE(2) `COMMA .RX_HALF(2.3) `COMMA .FAULT(3))
    `CASE(filt_dying, .OVERSAMPLE(3) `COMMA .DIVIDE(2) `COMMA .RX_HALF(2.3) `COMMA .FAULT(6))
    `CASE(ring_plain, .OVERSAMPLE(1) `COMMA .DIVIDE(8) `COMMA .RX_HALF(4.7) `COMMA .FAULT(11))
    `CASE(ring_filt, .OVERSAMPLE(3) `COMMA .DIVIDE(8) `COMMA .RX_HALF(4.7) `COMMA .FAULT(11))

    initial begin
        $dumpfile("chiplet_link_rx_tb.vcd");
        $dumpvars(1, chiplet_link_rx_tb);
        wait (plain_done && one_lane_done && three_lanes_done && one_beat_done && narrow_done && slow_taker_done
              && small_fifo_done && fast_sender_done && slow_sender_done && turned_done && turned_refused_done
              && swapped_done && bit_error_done && no_waiting_done && dead_clock_done && dying_clock_done
              && reset_asleep_done && retrain_often_done && late_swap_done && late_low_done && late_high_done
              && over_done && over_slow_done && over_tight_done && over_taker_done && over_swapped_done
              && over_bit_error_done && over_dying_done && over_asleep_done && over_late_low_done
              && filt_done && filt_two_done && filt_taker_done && filt_swapped_done && filt_bit_error_done
              && filt_dying_done && ring_plain_done && ring_filt_done);
        //     case            name                     words errors up bad reversed
        `CHECK(plain,          "four lanes",              120,  0, 1, 0, 0)
        `CHECK(one_lane,       "one lane",                120,  0, 1, 0, 0)
        `CHECK(three_lanes,    "three lanes",             120,  0, 1, 0, 0)
        `CHECK(one_beat,       "a frame in one beat",     120,  0, 1, 0, 0)
        `CHECK(narrow,         "one-bit words",           120,  0, 1, 0, 0)
        `CHECK(slow_taker,     "a slow consumer",         120,  0, 1, 0, 0)
        `CHECK(small_fifo,     "eight FIFO words",        120,  0, 1, 0, 0)
        `CHECK(fast_sender,    "a fast sender",           120,  0, 1, 0, 0)
        `CHECK(slow_sender,    "a slow sender",           120,  0, 1, 0, 0)
        `CHECK(turned,         "lanes reversed",          120,  0, 1, 0, 1)
        `CHECK(turned_refused, "reversal refused",          0,  0, 0, 1, 0)
        `CHECK(swapped,        "two lanes swapped",         0,  0, 0, 1, 0)
        `CHECK(bit_error,      "one flipped bit",         119,  1, 1, 0, 0)
        `CHECK(no_waiting,     "ready ignored",            -1, -2, 1, 0, 0)
        `CHECK(dead_clock,     "no link clock",             0,  0, 0, 0, 0)
        `CHECK(dying_clock,    "the link clock stops",     -1, -1, 0, 0, 0)
        `CHECK(reset_asleep,   "reset, the sender asleep", -1, -1, 0, 0, 0)
        `CHECK(retrain_often,  "a pattern every 3 frames", 120,  0, 1, 0, 0)
        `CHECK(late_swap,      "lanes swapped under way",  -1, -1, 0, 1, 0)
        `CHECK(late_low,       "a lane stuck low",         -1, -1, 0, 1, 0)
        `CHECK(late_high,      "a lane stuck high",        -1, -1, 0, 1, 0)
        `CHECK(over,           "sampled, 4 clocks a beat", 120,  0, 1, 0, 0)
        `CHECK(over_slow,      "sampled, a slow link",    120,  0, 1, 0, 0)
        `CHECK(over_tight,     "sampled, 3 clocks a beat", 120,  0, 1, 0, 0)
        `CHECK(over_taker,     "sampled, a slow consumer", 120,  0, 1, 0, 0)
        `CHECK(over_swapped,   "sampled, lanes swapped",    0,  0, 0, 1, 0)
        `CHECK(over_bit_error, "sampled, a flipped bit",  119,  1, 1, 0, 0)
        `CHECK(over_dying,     "sampled, the clock stops", -1, -1, 0, 0, 0)
        `CHECK(over_asleep,    "sampled, sender asleep",   -1, -1, 0, 0, 0)
        `CHECK(over_late_low,  "sampled, a lane stuck low", -1, -1, 0, 1, 0)
        `CHECK(filt,           "filtered, 3 samples",     120,  0, 1, 0, 0)
        `CHECK(filt_two,       "filtered, 2 samples",     120,  0, 1, 0, 0)
        `CHECK(filt_taker,     "filtered, slow consumer", 120,  0, 1, 0, 0)
        `CHECK(filt_swapped,   "filtered, lanes swapped",   0,  0, 0, 1, 0)
        `CHECK(filt_bit_error, "filtered, a flipped bit", 119,  1, 1, 0, 0)
        `CHECK(filt_dying,     "filtered, clock stops",    -1, -1, 0, 0, 0)
        `CHECK(ring_filt,      "ringing, filtered",       120,  0, 1, 0, 0)
        // The same ringing must trouble a receiver without the filter, or the case above proves nothing.
        if (ring_plain_got == 120 && ring_plain_errors == 0) begin
            $display("FAIL: ringing, unfiltered: all 120 words arrived without an error");
            failures = failures + 1;
        end
        if (over_late_low_got > 50) begin
            $display("FAIL: sampled, a lane stuck low: went on for %0d words", over_late_low_got);
            failures = failures + 1;
        end
        // Found within a few frames of the next pattern, not after thousands of words.
        if (late_swap_got > 80 || late_low_got > 80 || late_high_got > 80) begin
            $display("FAIL: a lane fault under way went on for %0d, %0d, %0d words", late_swap_got, late_low_got, late_high_got);
            failures = failures + 1;
        end
        if (failures == 0) $display("PASS");
        $finish;
    end

    initial begin
        #2000000;                       // ten times what a good run takes
        $display("FAIL: timeout");
        $finish;
    end
endmodule
