# Chiplet link, sender

A link between two chips in one package (chiplets), two FPGA boards, or two halves of a design you plan to
split: words go in at one end as a valid/ready stream and come out at the other end the same way.
`chiplet_link_tx` is the sending end, `chiplet_link_rx` the receiving one. For both directions use a pair each way.

```verilog
wire        link_clk, link_valid, link_ready;
wire [3:0]  link_data;
chiplet_link_tx #(.WIDTH(32), .LANES(4)) u_link_tx (
    .clk(clk), .rst_n(rst_n),
    .s_data(word), .s_valid(word_valid), .s_ready(word_ready),
    .link_clk(link_clk), .link_valid(link_valid), .link_data(link_data), .link_ready(link_ready));
```

`LANES` is the trade: 40 lanes carry a 32-bit word in one beat, 4 lanes in ten, 1 lane in forty. A beat is one
`link_clk` period, two of `clk`. The sender holds one word while the link is busy (`s_ready` low).

## On the wires

| Wire | Direction | |
|---|---|---|
| `link_clk` | to the receiver | `clk` / 2 (`clk` / (2 × `DIVIDE`)), always running. Data changes where it falls and is taken where it rises. |
| `link_valid` | to the receiver | High for the beats of a frame. |
| `link_data[LANES-1:0]` | to the receiver | A frame is `{crc8, word}`, `LANES` bits a beat, bit 0 first on lane 0. |
| `link_ready` | from the receiver | High: the receiver knows the lanes and has room. Frames start only then. |

Between frames the lanes carry a training pattern, again and again: a beat of all ones, a beat of all zeros, then
each lane's own number, lowest bit first. From it the receiver knows which wire is which before it trusts any
data, so two swapped wires in a package or a cable are found, not silently wrong.

A busy stream leaves no gap between frames, so after `RETRAIN` frames in a row (256 by default) the sender makes
one: a whole pattern, then on with the data. A wire that comes loose or gets swapped while data flows is found
within that many frames.

The CRC is CRC-8 (x⁸ + x² + x + 1, start value FF) over the word from bit 0 up. There is no retry: a frame with a
wrong CRC is dropped at the receiver, which reports it.

Half the clock is too fast for jumper wires between two boards or a long cable: `DIVIDE` slows the link's clock to
`clk` / (2 × `DIVIDE`) (and the receiver's `TIMEOUT` must then cover sixteen times `DIVIDE` clocks).

On a chip give it `rst_n`; on an FPGA tie `rst_n` to `1'b1`. Constrain `link_clk` at the receiving end as a clock
of half `clk`'s frequency.
