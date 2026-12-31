// The receiving end of a die-to-die link (chiplet_link_tx is the sender and describes the wires):
// frames from LANES data wires beside the sender's forwarded clock come out as a valid/ready stream
// of WIDTH bits on this side's own clock.
//
// Two clock domains: the link's clock (everything that looks at the wires) and `clk` (the stream
// and the status). Words cross in a FIFO with Gray-code pointers; `link_ready` tells the sender to
// pause while the FIFO is half full (the other half takes the frames already on their way).
//
//   m_data / m_valid / m_ready   the stream, in the order sent. m_data is valid with m_valid and
//               stays until taken.
//   link_up     the lanes were recognised in a training pattern and the link's clock is alive.
//   lane_error  the training pattern shows the lanes out of order (two wires swapped) or can't be
//               read at all (a wire loose or stuck): nothing is accepted until a pattern reads right.
//   reversed    the lanes arrive in reverse order and REVERSAL is 1: they are turned back here.
//   error       one clk long: a frame was dropped (CRC wrong, lanes not known, or no room). There
//               is no retry: the word is lost, and the design hears about it.
//
// The other end may wake up later (another chip, another board): until its clock runs, this side
// sees an empty link that is down. TIMEOUT must be longer than eight of the link's clocks, counted
// in clk.
//
// Between FPGA boards over ordinary pins, OVERSAMPLE 1 samples the wires with clk instead of
// clocking this side with link_clk (the link at clk / 4 or slower: the sender's DIVIDE).
// OVERSAMPLE 2 or more is a glitch filter on top: a wire's value changes only after that many equal
// samples in a row. Over jumper wires a fast clk sees the ringing on an edge of the link's clock as
// a second edge (found between two boards at 100 MHz; three samples ended it).
module chiplet_link_rx #(
    parameter WIDTH      = 32,
    parameter LANES      = 4,
    parameter REVERSAL   = 1,               // accept the lanes in reverse order
    parameter DEPTH_LOG2 = 4,               // FIFO words: 2^DEPTH_LOG2 (8 only with two beats a frame or more)
    parameter TIMEOUT    = 1024,             // clk cycles without a beat from the link: link_up falls
    // 1: the link's wires are sampled with clk instead of clocking this side with link_clk. For a link
    // over ordinary FPGA pins and jumper wires, where a clock from a pin can't be trusted as a clock.
    // The link's clock must then be at most a quarter of clk (the sender's DIVIDE 2 or more).
    // 2 or more: the same, and a wire changes its value only after this many equal samples in a row
    // (a glitch filter). The link's clock is then at most clk / (2 * (OVERSAMPLE + 1)).
    parameter OVERSAMPLE = 0
) (
    input  wire             clk,
    // Reset, active low, synchronous to clk (the link's side follows it without needing the link's
    // clock). A chip needs it; on an FPGA tie it to 1'b1 or the board's reset.
    input  wire             rst_n,

    output wire [WIDTH-1:0] m_data,
    output wire             m_valid,
    input  wire             m_ready,

    output reg              link_up = 1'b0,
    output reg              lane_error = 1'b0,
    output reg              reversed = 1'b0,
    output reg              error = 1'b0,

    input  wire             link_clk,
    input  wire             link_valid,
    input  wire [LANES-1:0] link_data,
    output reg              link_ready = 1'b0
);
    localparam FRAME   = WIDTH + 8;
    localparam BEATS   = (FRAME + LANES - 1) / LANES;
    localparam PADDED  = BEATS * LANES;
    localparam ID_BITS = LANES > 1 ? $clog2(LANES) : 1;
    localparam CW      = $clog2((BEATS > ID_BITS ? BEATS : ID_BITS) + 1);
    localparam A       = DEPTH_LOG2;
    localparam TW      = $clog2(TIMEOUT + 1);

    function [7:0] crc8(input [WIDTH-1:0] word);
        integer n;
        reg [7:0] c;
        begin
            c = 8'hFF;
            for (n = 0; n < WIDTH; n = n + 1)
                c = (c[7] ^ word[n]) ? {c[6:0], 1'b0} ^ 8'h07 : {c[6:0], 1'b0};
            crc8 = c;
        end
    endfunction

    // ---------------------------------------------------------------- the link's clock domain

    // This side's clock and its beats: the link's own clock, every edge a beat; or (OVERSAMPLE) clk,
    // with a beat where the link's clock is seen to have risen. The wires are taken with it: they
    // change where the link's clock falls, half a period away.
    wire             lclk, beat, valid_w;
    wire [LANES-1:0] data_w;
    generate if (OVERSAMPLE > 1) begin : g_filtered
        // Two flip-flops against metastability, then the last OVERSAMPLE samples of every wire: all
        // ones set its filtered value, all zeros clear it. Clock, valid and data get the same delay.
        localparam N = OVERSAMPLE;
        reg [1:0]                 clk_m = 2'b00, valid_m = 2'b00;
        reg [LANES-1:0]           data_m1 = {LANES{1'b0}}, data_m2 = {LANES{1'b0}};
        reg [N-2:0]               clk_h = {(N-1){1'b0}}, valid_h = {(N-1){1'b0}};
        reg                       clk_f = 1'b0, clk_fp = 1'b0, valid_f = 1'b0;
        reg [LANES-1:0]           data_f = {LANES{1'b0}};
        wire [N-1:0]              clk_run = {clk_h, clk_m[1]};
        wire [N-1:0]              valid_run = {valid_h, valid_m[1]};
        genvar g;
        for (g = 0; g < LANES; g = g + 1) begin : g_lane
            reg [N-2:0]  h = {(N-1){1'b0}};
            wire [N-1:0] run = {h, data_m2[g]};
            always @(posedge clk) begin
                if (!rst_n) begin
                    h <= {(N-1){1'b0}};
                    data_f[g] <= 1'b0;
                end else begin
                    h <= run[N-2:0];
                    if (&run) data_f[g] <= 1'b1; else if (~|run) data_f[g] <= 1'b0;
                end
            end
        end
        always @(posedge clk) begin
            if (!rst_n) begin
                clk_m <= 2'b00;
                valid_m <= 2'b00;
                data_m1 <= {LANES{1'b0}};
                data_m2 <= {LANES{1'b0}};
                clk_h <= {(N-1){1'b0}};
                valid_h <= {(N-1){1'b0}};
                clk_f <= 1'b0;
                clk_fp <= 1'b0;
                valid_f <= 1'b0;
            end else begin
                clk_m <= {clk_m[0], link_clk};
                valid_m <= {valid_m[0], link_valid};
                data_m1 <= link_data;
                data_m2 <= data_m1;
                clk_h <= clk_run[N-2:0];
                valid_h <= valid_run[N-2:0];
                if (&clk_run) clk_f <= 1'b1; else if (~|clk_run) clk_f <= 1'b0;
                if (&valid_run) valid_f <= 1'b1; else if (~|valid_run) valid_f <= 1'b0;
                clk_fp <= clk_f;
            end
        end
        assign lclk = clk;
        assign beat = clk_f && !clk_fp;
        assign valid_w = valid_f;
        assign data_w = data_f;
    end else if (OVERSAMPLE != 0) begin : g_oversample
        reg [2:0]       clk_s = 3'b000;
        reg [1:0]       valid_s = 2'b00;
        reg [LANES-1:0] data_s1 = {LANES{1'b0}}, data_s2 = {LANES{1'b0}};
        always @(posedge clk) begin
            if (!rst_n) begin
                clk_s <= 3'b000;
                valid_s <= 2'b00;
                data_s1 <= {LANES{1'b0}};
                data_s2 <= {LANES{1'b0}};
            end else begin
                clk_s <= {clk_s[1:0], link_clk};
                valid_s <= {valid_s[0], link_valid};
                data_s1 <= link_data;
                data_s2 <= data_s1;
            end
        end
        assign lclk = clk;
        assign beat = clk_s[1] && !clk_s[2];
        assign valid_w = valid_s[1];
        assign data_w = data_s2;
    end else begin : g_forwarded
        assign lclk = link_clk;
        assign beat = 1'b1;
        assign valid_w = link_valid;
        assign data_w = link_data;
    end endgenerate

    // Its reset: asserted at once (no clock needed), released on the link's clock.
    reg [1:0] link_rst_sync = 2'b00;
    always @(posedge lclk or negedge rst_n) begin
        if (!rst_n) link_rst_sync <= 2'b00;
        else        link_rst_sync <= {link_rst_sync[0], 1'b1};
    end
    wire link_rst_n = link_rst_sync[1];

    // The wires, taken where the link's clock rises.
    reg             valid_in = 1'b0;
    reg [LANES-1:0] data_in = {LANES{1'b0}};

    // Training: 0 wait for the all-ones beat, 1 expect all zeros, 2 collect the lane numbers.
    reg [1:0]               train = 2'd0;
    reg [CW-1:0]            count = {CW{1'b0}};
    reg [LANES*ID_BITS-1:0] ids = {(LANES * ID_BITS){1'b0}};
    reg                     trained = 1'b0, turned = 1'b0, lanes_bad = 1'b0;
    // Beats between frames in which no pattern began: a whole pattern's length, and a lane is stuck
    // (the all-ones beat can't arrive). The sender's gap after RETRAIN frames is just that long.
    reg [CW:0]              unread = {(CW + 1){1'b0}};

    // The lane numbers read so far with this beat's bit added.
    reg [LANES*ID_BITS-1:0] ids_now;
    reg                     in_order, in_reverse;
    integer i;
    always @* begin
        ids_now = ids;
        for (i = 0; i < LANES; i = i + 1) ids_now[i * ID_BITS + count] = data_in[i];
        in_order = 1'b1;
        in_reverse = LANES > 1;
        for (i = 0; i < LANES; i = i + 1) begin
            if (ids_now[i * ID_BITS +: ID_BITS] != i) in_order = 1'b0;
            if (ids_now[i * ID_BITS +: ID_BITS] != LANES - 1 - i) in_reverse = 1'b0;
        end
    end

    // The beat with the lanes in order.
    reg [LANES-1:0] lanes;
    always @* begin
        for (i = 0; i < LANES; i = i + 1) lanes[i] = turned ? data_in[LANES - 1 - i] : data_in[i];
    end

    // A frame.
    reg                in_frame = 1'b0;
    reg [PADDED-1:0]   bits = {PADDED{1'b0}};
    wire [PADDED-1:0]  bits_now = (bits >> LANES) | ({{(PADDED - LANES){1'b0}}, lanes} << (PADDED - LANES));
    wire               frame_end = valid_in && (in_frame ? count == BEATS - 1 : BEATS == 1);
    // A complete frame takes two clocks to the FIFO: one in a register of its own (not behind the
    // lanes' turning and the last beat), one for its CRC — the long path of this side otherwise.
    reg [FRAME-1:0]    frame = {FRAME{1'b0}};
    reg                frame_valid = 1'b0;
    reg [WIDTH-1:0]    word = {WIDTH{1'b0}};
    reg                word_valid = 1'b0, crc_ok = 1'b0;

    // The FIFO's write side. (The read pointer lives in clk's domain, below.)
    reg [A:0]       rd_bin = {(A + 1){1'b0}}, rd_gray = {(A + 1){1'b0}};
    reg [WIDTH-1:0] memory [0:(1 << A)-1];
    reg [A:0]       wr_bin = {(A + 1){1'b0}}, wr_gray = {(A + 1){1'b0}};
    reg [A:0]       rd_gray_w1 = {(A + 1){1'b0}}, rd_gray_w2 = {(A + 1){1'b0}};
    // The read pointer here, in binary. (A function, not an always block: with every register
    // starting at a known value nothing would ever trigger the block in a simulation.)
    function [A:0] binary(input [A:0] gray);
        integer k;
        begin
            binary[A] = gray[A];
            for (k = A - 1; k >= 0; k = k - 1) binary[k] = binary[k + 1] ^ gray[k];
        end
    endfunction
    wire [A:0] rd_bin_w = binary(rd_gray_w2);
    wire [A:0] used = wr_bin - rd_bin_w;
    // No room, from a register (one clock old, so it says so two words early): the count is the
    // end of a long path, a word's way into the memory the start of another.
    reg        full = 1'b0;
    wire       accept = word_valid && crc_ok && trained && !full;
    wire [A:0] wr_bin_next = wr_bin + accept;

    reg dropped = 1'b0;         // toggles for every frame dropped
    reg [3:0] pulse = 4'd0;     // counts the link's clock
    wire alive = pulse[3];   // toggles every eight link clocks: slow enough for clk to see

    always @(posedge lclk) begin
        if (beat && accept) memory[wr_bin[A-1:0]] <= word;
    end

    // Reset without a clock: the other die may still be in its reset, its clock not yet running,
    // while this side's stream end already works and must see an empty, untrained link.
    always @(posedge lclk or negedge link_rst_n) begin
        if (!link_rst_n) begin
            valid_in <= 1'b0;
            data_in <= {LANES{1'b0}};
            frame <= {FRAME{1'b0}};
            frame_valid <= 1'b0;
            word <= {WIDTH{1'b0}};
            word_valid <= 1'b0;
            crc_ok <= 1'b0;
            train <= 2'd0;
            count <= {CW{1'b0}};
            ids <= {(LANES * ID_BITS){1'b0}};
            trained <= 1'b0;
            turned <= 1'b0;
            lanes_bad <= 1'b0;
            unread <= {(CW + 1){1'b0}};
            in_frame <= 1'b0;
            bits <= {PADDED{1'b0}};
            wr_bin <= {(A + 1){1'b0}};
            wr_gray <= {(A + 1){1'b0}};
            rd_gray_w1 <= {(A + 1){1'b0}};
            rd_gray_w2 <= {(A + 1){1'b0}};
            dropped <= 1'b0;
            full <= 1'b0;
            pulse <= 4'd0;
            link_ready <= 1'b0;
        end else if (beat) begin
            valid_in <= valid_w;
            data_in <= data_w;
            frame_valid <= frame_end;
            if (frame_end) frame <= bits_now[FRAME-1:0];
            word_valid <= frame_valid;
            word <= frame[WIDTH-1:0];
            crc_ok <= frame[WIDTH +: 8] == crc8(frame[WIDTH-1:0]);
            if (word_valid && !accept) dropped <= ~dropped;
            pulse <= pulse + 1'b1;
            {rd_gray_w2, rd_gray_w1} <= {rd_gray_w1, rd_gray};
            wr_bin <= wr_bin_next;
            wr_gray <= (wr_bin_next >> 1) ^ wr_bin_next;
            // Room for the frames still on their way after ready falls: half the FIFO.
            link_ready <= trained && used < (1 << (A - 1));
            full <= used >= (1 << A) - 2;

            if (valid_in) begin
                train <= 2'd0;
                bits <= bits_now;
                if (frame_end) begin
                    in_frame <= 1'b0;
                    count <= {CW{1'b0}};
                end else begin
                    in_frame <= 1'b1;
                    count <= in_frame ? count + 1'b1 : {{(CW - 1){1'b0}}, 1'b1};
                end
            end else begin
                in_frame <= 1'b0;
                count <= {CW{1'b0}};
                case (train)
                    2'd0: begin
                        if (&data_in) begin
                            train <= 2'd1;
                            unread <= {(CW + 1){1'b0}};
                        end else if (unread == ID_BITS + 1) begin
                            trained <= 1'b0;
                            turned <= 1'b0;
                            lanes_bad <= 1'b1;
                        end else unread <= unread + 1'b1;
                    end
                    2'd1: begin
                        train <= ~|data_in ? 2'd2 : &data_in ? 2'd1 : 2'd0;
                        // All ones, then neither all zeros nor all ones: a lane stuck high.
                        if (|data_in && !(&data_in)) begin
                            trained <= 1'b0;
                            turned <= 1'b0;
                            lanes_bad <= 1'b1;
                        end
                    end
                    default: begin
                        ids <= ids_now;
                        count <= count + 1'b1;
                        if (count == ID_BITS - 1) begin
                            train <= 2'd0;
                            count <= {CW{1'b0}};
                            trained <= in_order || (in_reverse && REVERSAL != 0);
                            turned <= !in_order && in_reverse && REVERSAL != 0;
                            lanes_bad <= !(in_order || (in_reverse && REVERSAL != 0));
                        end
                    end
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------- clk's domain

    reg [A:0]  wr_gray_r1 = {(A + 1){1'b0}}, wr_gray_r2 = {(A + 1){1'b0}};
    wire       empty = rd_gray == wr_gray_r2;
    assign m_valid = !empty;
    assign m_data = memory[rd_bin[A-1:0]];
    wire [A:0] rd_bin_next = rd_bin + (m_valid && m_ready);

    reg [2:0]    dropped_sync = 3'b000, alive_sync = 3'b000;
    reg [1:0]    trained_sync = 2'b00, turned_sync = 2'b00, bad_sync = 2'b00;
    reg [TW-1:0] quiet = {TW{1'b0}};

    always @(posedge clk) begin
        if (!rst_n) begin
            rd_bin <= {(A + 1){1'b0}};
            rd_gray <= {(A + 1){1'b0}};
            wr_gray_r1 <= {(A + 1){1'b0}};
            wr_gray_r2 <= {(A + 1){1'b0}};
            dropped_sync <= 3'b000;
            alive_sync <= 3'b000;
            trained_sync <= 2'b00;
            turned_sync <= 2'b00;
            bad_sync <= 2'b00;
            quiet <= {TW{1'b0}};
            link_up <= 1'b0;
            lane_error <= 1'b0;
            reversed <= 1'b0;
            error <= 1'b0;
        end else begin
            {wr_gray_r2, wr_gray_r1} <= {wr_gray_r1, wr_gray};
            rd_bin <= rd_bin_next;
            rd_gray <= (rd_bin_next >> 1) ^ rd_bin_next;

            dropped_sync <= {dropped_sync[1:0], dropped};
            alive_sync <= {alive_sync[1:0], alive};
            trained_sync <= {trained_sync[0], trained};
            turned_sync <= {turned_sync[0], turned};
            bad_sync <= {bad_sync[0], lanes_bad};

            error <= dropped_sync[2] ^ dropped_sync[1];
            if (alive_sync[2] ^ alive_sync[1]) quiet <= {TW{1'b0}};
            else if (quiet != TIMEOUT) quiet <= quiet + 1'b1;
            link_up <= trained_sync[1] && quiet != TIMEOUT;
            lane_error <= bad_sync[1] && quiet != TIMEOUT;
            reversed <= turned_sync[1] && quiet != TIMEOUT;
        end
    end
endmodule
