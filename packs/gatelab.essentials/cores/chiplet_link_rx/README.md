# Chiplet link, receiver

The receiving end of the link `chiplet_link_tx` sends (see there for the wires): frames from the data wires come
out as a valid/ready stream on this side's own clock. The two ends need no common clock.

```verilog
wire [31:0] word;
wire        word_valid, link_up, lane_error, reversed, error;
chiplet_link_rx #(.WIDTH(32), .LANES(4)) u_link_rx (
    .clk(clk), .rst_n(rst_n),
    .m_data(word), .m_valid(word_valid), .m_ready(1'b1),
    .link_up(link_up), .lane_error(lane_error), .reversed(reversed), .error(error),
    .link_clk(link_clk), .link_valid(link_valid), .link_data(link_data), .link_ready(link_ready));
```

What it tells you:

| Output | |
|---|---|
| `link_up` | The lanes were recognised and the link's clock is running. Low after `TIMEOUT` clocks without it. |
| `lane_error` | The training pattern shows the lanes out of order (wires swapped), or it can't be read at all (a wire loose or stuck). Nothing is accepted until a pattern reads right; `link_up` is low meanwhile. |
| `reversed` | The lanes arrive in reverse order (dies facing each other) and are turned back here. `REVERSAL = 0` refuses that instead. |
| `error` | One clock long: a frame was dropped (wrong CRC, lanes not known, or no room). The word is lost. |

Words wait in a FIFO of 2^`DEPTH_LOG2` entries between the two clocks. When it is half full `link_ready` falls and
the sender pauses; the other half takes the frames already on their way. 16 entries (the default) are safe for any
lane count; 8 are enough when a frame takes two beats or more.

The other end may wake up later than this one (another chip, another board). Until its clock runs, this side sees
an empty link that is down, whatever state it was in before: the link's side is reset without needing the link's
clock.

`TIMEOUT` must be longer than eight of the link's clocks, counted in `clk` — raise it when the sender's clock is
much slower than this side's. On a chip give it `rst_n`; on an FPGA tie `rst_n` to `1'b1`. `link_clk` is a second
clock of the design: constrain it at the sender's `clk` / 2, and bring it in on a clock pin.

**Between FPGA boards, over ordinary pins and jumper wires**, set `OVERSAMPLE` to 1: the receiver then samples the
link's wires with `clk` and never uses `link_clk` as a clock — no second clock to constrain, no clock on a pin that
isn't a clock pin. The link must be slow enough for that: at most `clk` / 4, so give the sender a `DIVIDE` of 2 or
more (and one that the wires carry; 1–2 MHz is safe for jumper wires).

A fast `clk` sees more than the link sends: over a jumper wire the ringing on an edge of the link's clock can read
as a second edge, and frames fail their CRC (seen between two boards with the receiver at 100 MHz; the one at 27 MHz
saw nothing). `OVERSAMPLE` 2 or more adds a glitch filter: a wire's value changes only after that many equal
samples in a row. 3 is a good value where `clk` is 50 MHz or more; the link's clock must then be at most
`clk` / (2 × (`OVERSAMPLE` + 1)), so `clk` / 8 for 3.
