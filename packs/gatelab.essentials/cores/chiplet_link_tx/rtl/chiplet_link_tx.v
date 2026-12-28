// The sending end of a die-to-die link: a valid/ready stream of WIDTH bits goes out over LANES data
// wires beside a forwarded clock. chiplet_link_rx is the other end. Between two chips in one package,
// two FPGA boards, or two halves of one design that will become two chips.
//
//   link_clk    clk / 2 (clk / (2 * DIVIDE)), free running. The data wires change where it falls; the receiver takes
//               them where it rises (the edge opposite to the one they change on).
//   link_valid  high for the beats of a frame.
//   link_data   a frame is {crc8, word}, LANES bits a beat, bit 0 first on lane 0: beat b, lane i
//               carries bit b * LANES + i. A frame has (WIDTH + 8) / LANES beats, rounded up; frames
//               may follow each other directly.
//   link_ready  from the receiver (its own clock): it knows the lanes and has room. Frames start
//               only while it is high.
//
// Between frames the lanes carry the training pattern, over and over: one beat all ones, one beat
// all zeros, then each lane's own number, lowest bit first. The receiver reads from it which wire
// is which lane, so swapped wires are found before any data is trusted. A busy stream leaves no
// gap, so after RETRAIN frames in a row the sender makes one: a whole pattern, then on with the data.
// Wires that come loose or get swapped while data flows are found within that many frames.
//
// One word waits in the sender (`s_ready` falls) until the link takes it: a word costs
// 2 * DIVIDE * beats clocks, plus the receiver's pauses. DIVIDE slows the link for wires that can't
// carry half the clock: jumper wires between two boards, a long cable. CRC-8 is x^8 + x^2 + x + 1, start value FF, over
// the word from bit 0 up.
module chiplet_link_tx #(
    parameter WIDTH = 32,
    parameter LANES = 4,
    parameter RETRAIN = 256,            // a training pattern at least every so many frames
    parameter DIVIDE = 1                // the link's clock is clk / (2 * DIVIDE)
) (
    input  wire             clk,
    // Reset, active low, synchronous: the link's clock low, nothing held. A chip needs it (its
    // registers power up in no defined state); on an FPGA tie it to 1'b1 or the board's reset.
    input  wire             rst_n,

    input  wire [WIDTH-1:0] s_data,
    input  wire             s_valid,
    output wire             s_ready,

    output reg              link_clk = 1'b0,
    output reg              link_valid = 1'b0,
    output reg  [LANES-1:0] link_data = {LANES{1'b0}},
    input  wire             link_ready
);
    localparam FRAME   = WIDTH + 8;
    localparam BEATS   = (FRAME + LANES - 1) / LANES;
    localparam PADDED  = BEATS * LANES;
    localparam ID_BITS = LANES > 1 ? $clog2(LANES) : 1;
    localparam PATTERN = ID_BITS + 2;
    localparam CW      = $clog2((BEATS > PATTERN ? BEATS : PATTERN) + 1);
    localparam RW      = $clog2(RETRAIN + 1);
    localparam DW      = DIVIDE > 1 ? $clog2(DIVIDE) : 1;

    // The link's half clock: every DIVIDE clocks.
    reg [DW-1:0] phase = {DW{1'b0}};
    wire         tick = DIVIDE <= 1 || phase == DIVIDE - 1;

    // CRC-8, polynomial x^8 + x^2 + x + 1, over the word, bit 0 first.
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

    // One word waits here until the link takes it.
    reg [WIDTH-1:0] held = {WIDTH{1'b0}};
    reg             have = 1'b0;
    assign s_ready = !have;

    // The receiver's ready, from its clock into ours.
    reg [1:0] ready_sync = 2'b00;

    reg              in_frame = 1'b0;
    reg [CW-1:0]     beat = {CW{1'b0}};
    reg [PADDED-1:0] shift = {PADDED{1'b0}};

    wire [PADDED-1:0] frame_bits = {{(PADDED - FRAME){1'b0}}, crc8(held), held};
    wire              last = in_frame ? beat == BEATS - 1 : beat == PATTERN - 1;
    // Frames since the last whole pattern. At RETRAIN the next gap must be a whole pattern.
    reg [RW-1:0]      since = {RW{1'b0}};
    wire              pattern_end = !in_frame && last;
    wire              due = since >= RETRAIN;
    wire              start = have && ready_sync[1] && (!in_frame || last) && (!due || pattern_end);

    // The training pattern's beat n for every lane.
    function [LANES-1:0] training(input [CW-1:0] n);
        integer i;
        begin
            for (i = 0; i < LANES; i = i + 1)
                training[i] = n == 0 ? 1'b1 : n == 1 ? 1'b0 : (i >> (n - 2)) & 1'b1;
        end
    endfunction
    wire [CW-1:0] next_beat = last ? {CW{1'b0}} : beat + 1'b1;

    always @(posedge clk) begin
        if (!rst_n) begin
            link_clk <= 1'b0;
            link_valid <= 1'b0;
            link_data <= {LANES{1'b0}};
            ready_sync <= 2'b00;
            have <= 1'b0;
            held <= {WIDTH{1'b0}};
            in_frame <= 1'b0;
            beat <= {CW{1'b0}};
            shift <= {PADDED{1'b0}};
            since <= {RW{1'b0}};
            phase <= {DW{1'b0}};
        end else begin
            phase <= tick ? {DW{1'b0}} : phase + 1'b1;
            if (tick) link_clk <= ~link_clk;
            ready_sync <= {ready_sync[0], link_ready};
            if (s_valid && !have) begin
                held <= s_data;
                have <= 1'b1;
            end
            // The wires change where link_clk falls.
            if (tick && link_clk) begin
                if (pattern_end) since <= {RW{1'b0}};
                if (start) begin
                    since <= pattern_end ? {{(RW - 1){1'b0}}, 1'b1} : since + 1'b1;
                    // A frame's first beat; the rest follows from the shift register. A
                    // training pattern under way is cut short.
                    link_valid <= 1'b1;
                    link_data <= frame_bits[LANES-1:0];
                    shift <= frame_bits >> LANES;
                    in_frame <= 1'b1;
                    beat <= {CW{1'b0}};
                    have <= 1'b0;
                end else if (in_frame && !last) begin
                    link_data <= shift[LANES-1:0];
                    shift <= shift >> LANES;
                    beat <= beat + 1'b1;
                end else if (in_frame) begin
                    // The frame is out: the training pattern from its first beat.
                    in_frame <= 1'b0;
                    link_valid <= 1'b0;
                    link_data <= training({CW{1'b0}});
                    beat <= {CW{1'b0}};
                end else begin
                    link_data <= training(next_beat);
                    beat <= next_beat;
                end
            end
        end
    end
endmodule
