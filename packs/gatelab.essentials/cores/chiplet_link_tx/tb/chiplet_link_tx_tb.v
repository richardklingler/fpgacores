// Testbench for chiplet_link_tx: a model of the wires' reader, written on its own from the format's
// description (not chiplet_link_rx), follows the sender at several lane counts. It checks the
// training pattern between frames, every frame's bits and CRC, that the wires only change where the
// link's clock falls, that no frame starts while ready has been low for a while, and that a whole
// training pattern comes at least every RETRAIN frames.
// Prints PASS, or a FAIL line per problem.
`timescale 1ns / 1ps

module chiplet_link_tx_case #(
    parameter WIDTH = 32,
    parameter LANES = 4,
    parameter WORDS = 60,
    parameter RETRAIN = 256,
    parameter DIVIDE = 1,
    parameter PAUSES = 0                // 1: ready falls now and then
) (
    output reg     done = 1'b0,
    output reg signed [31:0] problems
);
    localparam FRAME   = WIDTH + 8;
    localparam BEATS   = (FRAME + LANES - 1) / LANES;
    localparam ID_BITS = LANES > 1 ? $clog2(LANES) : 1;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    function [WIDTH-1:0] pattern(input integer n);
        reg [127:0] x;
        reg [31:0]  y;
        begin
            y = 32'h7F4A7C15 * (n + 3) ^ (32'h3C6EF372 >> (n % 5));
            x = {4{y}};
            pattern = x[WIDTH-1:0] ^ (n << 1);
        end
    endfunction

    reg  [WIDTH-1:0] s_data = 0;
    reg              s_valid = 0, ready = 0;
    wire             s_ready, link_clk, link_valid;
    wire [LANES-1:0] link_data;
    integer          sent = 0;

    chiplet_link_tx #(.WIDTH(WIDTH), .LANES(LANES), .RETRAIN(RETRAIN), .DIVIDE(DIVIDE)) dut (
        .clk(clk), .rst_n(rst_n), .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .link_clk(link_clk), .link_valid(link_valid), .link_data(link_data), .link_ready(ready));

    always @(posedge clk) begin
        if (rst_n && (!s_valid || s_ready)) begin
            if (sent < WORDS) begin s_data <= pattern(sent); s_valid <= 1'b1; sent <= sent + 1; end
            else s_valid <= 1'b0;
        end
    end

    initial problems = 0;
    task problem(input [8*40-1:0] what);
        begin
            if (problems < 5) $display("FAIL: %0d lanes: %0s (at %0t)", LANES, what, $time);
            problems = problems + 1;
        end
    endtask

    // The wires change only where the link's clock falls: never within 4 ns before a rising edge
    // or with it (looked at 1 ns after the edge, so a change at the edge itself is seen).
    time changed = 0;
    always @(link_valid or link_data) changed = $time;
    always @(posedge link_clk) #1 if (rst_n && $time - changed < 5) problem("the wires change at the rising edge");

    // The link's clock: DIVIDE clocks high, DIVIDE clocks low.
    time rose = 0, fell = 0;
    always @(posedge link_clk) begin
        if (rst_n && fell != 0 && $time - fell != 10 * DIVIDE) problem("the link's clock is low for the wrong time");
        rose = rst_n ? $time : 0;
    end
    always @(negedge link_clk) begin
        if (rst_n && rose != 0 && $time - rose != 10 * DIVIDE) problem("the link's clock is high for the wrong time");
        fell = rst_n ? $time : 0;
    end

    // The CRC, bit by bit as the format says: x^8 + x^2 + x + 1, start FF, from bit 0 up.
    function [7:0] crc_of(input [WIDTH-1:0] word);
        integer   k;
        reg [7:0] c;
        reg       top;
        begin
            c = 8'hFF;
            for (k = 0; k < WIDTH; k = k + 1) begin
                top = c[7] ^ word[k];
                c = c << 1;
                if (top) c = c ^ 8'h07;
            end
            crc_of = c;
        end
    endfunction

    // The reader: every rising edge of the link's clock is a beat.
    reg [FRAME+LANES-1:0] bits = 0;
    integer beat = 0, frames = 0, idle = -1, low_for = 0, i, patterns = 0, in_a_row = 0;
    reg     was_valid = 0;
    always @(posedge link_clk) if (rst_n) begin
        low_for = ready ? 0 : low_for + 1;
        if (link_valid) begin
            if (!was_valid || beat == BEATS) begin
                beat = 0;
                bits = 0;
                if (low_for > 3) problem("a frame starts although ready is low");
            end
            for (i = 0; i < LANES; i = i + 1) bits[beat * LANES + i] = link_data[i];
            beat = beat + 1;
            if (beat == BEATS) begin
                if (bits[WIDTH-1:0] !== pattern(frames)) problem("a frame carries the wrong word");
                if (bits[WIDTH +: 8] !== crc_of(bits[WIDTH-1:0])) problem("a frame's CRC is wrong");
                frames = frames + 1;
                in_a_row = in_a_row + 1;
                if (in_a_row > RETRAIN) problem("more frames in a row than RETRAIN");
            end
            idle = 0;                   // the pattern starts again after a frame
        end else begin
            if (was_valid && beat != BEATS) problem("a frame was cut short");
            // Beat `idle` of the training pattern; before the first all-ones beat nothing is known.
            if (idle < 0) begin
                if (&link_data) idle = 1;
            end else begin
                for (i = 0; i < LANES; i = i + 1)
                    if (link_data[i] !== (idle == 0 ? 1'b1 : idle == 1 ? 1'b0 : ((i >> (idle - 2)) & 1) == 1))
                        problem("the training pattern is wrong");
                if (idle == ID_BITS + 1) begin patterns = patterns + 1; in_a_row = 0; end
                idle = idle == ID_BITS + 1 ? 0 : idle + 1;
            end
        end
        was_valid = link_valid;
    end

    integer n;
    initial begin
        #103 rst_n = 1;
        // No frame before the receiver is ready: the pattern only.
        #(2000 * DIVIDE);
        if (frames != 0) problem("frames before ready");
        if (patterns < 3) problem("no training pattern while waiting");
        ready = 1;
        if (PAUSES) begin
            for (n = 0; n < 12; n = n + 1) begin
                #(700 + 130 * n) ready = 0;
                #(300 + 90 * n) ready = 1;
            end
        end
        wait (frames == WORDS);
        #(2000 * DIVIDE);
        if (frames != WORDS) problem("more frames than words");
        if (link_valid) problem("valid stays high after the last frame");
        done = 1'b1;
    end
endmodule

module chiplet_link_tx_tb;
    wire d1, d2, d3, d4, d5, d6, d7, d8, d9, d10;
    wire signed [31:0] p1, p2, p3, p4, p5, p6, p7, p8, p9, p10;
    chiplet_link_tx_case #(.LANES(4)) four (.done(d1), .problems(p1));
    chiplet_link_tx_case #(.LANES(1)) one (.done(d2), .problems(p2));
    chiplet_link_tx_case #(.LANES(3)) three (.done(d3), .problems(p3));
    chiplet_link_tx_case #(.LANES(40)) one_beat (.done(d4), .problems(p4));
    chiplet_link_tx_case #(.LANES(4), .PAUSES(1)) pauses (.done(d5), .problems(p5));
    chiplet_link_tx_case #(.LANES(40), .PAUSES(1)) pauses_one_beat (.done(d6), .problems(p6));
    chiplet_link_tx_case #(.LANES(40), .RETRAIN(5)) retrain (.done(d7), .problems(p7));
    chiplet_link_tx_case #(.LANES(3), .RETRAIN(1)) retrain_each (.done(d8), .problems(p8));

    // A slow link: its clock a tenth and a sixth of half the clock, and still clk's half period long each way.
    chiplet_link_tx_case #(.LANES(4), .DIVIDE(5), .PAUSES(1)) slow (.done(d9), .problems(p9));
    chiplet_link_tx_case #(.LANES(40), .DIVIDE(3), .RETRAIN(2)) slow_one_beat (.done(d10), .problems(p10));

    initial begin
        $dumpfile("chiplet_link_tx_tb.vcd");
        $dumpvars(1, chiplet_link_tx_tb);
        wait (d1 && d2 && d3 && d4 && d5 && d6 && d7 && d8 && d9 && d10);
        if (p1 + p2 + p3 + p4 + p5 + p6 + p7 + p8 + p9 + p10 == 0) $display("PASS");
        $finish;
    end

    initial begin
        #1000000;                       // ten times what a good run takes
        $display("FAIL: timeout");
        $finish;
    end
endmodule
