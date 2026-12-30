// lcd_spi_tx - everything the ST7789 panel needs: write-only SPI, reset and
// backlight
//
// Pixels arrive on an AXI4-Stream port (from a DMA) and commands through
// AXI4-Lite. Both leave on the same serial line, commands first, and every
// byte carries its own D/C level, so D/C can never be out of step with the
// data. The stream is throttled with tready: nothing overflows, however fast
// the DMA is.
//
// SPI mode 3: SCL idles high, data changes on the falling edge and is sampled
// on the rising edge, MSB first. CS is tied low on the board.
//
// Registers (32-bit)
//   0x00 ID       RO  0x4C534354
//   0x04 TIMING   RW  [7:0] clocks SCL is low - 1, [15:8] clocks high - 1
//   0x08 CMD      WO  [8] D/C (1 = data), [7:0] byte; pushes the command FIFO
//   0x0C PIXELS   WO  bytes to take from the stream once the FIFO is empty.
//                     Starts a job: IRQ done is raised when it has all been
//                     shifted out. 0 just waits for the commands.
//   0x10 STATUS   RO  [0] busy, [1] FIFO full, [2] FIFO empty, [15:8] level
//   0x14 IRQ      RW  [0] done (write 1 to clear), [8] enable
//   0x18 LEFT     RO  pixel bytes still to send
//   0x1C CTRL     WO  [0] abort: drop the FIFO and the pixel count
//   0x20 PANEL    RW  [0] level of the panel's reset pin, 0 = in reset
//   0x24 BL       RW  [7:0] backlight: 0 = off, 255 = on, between = PWM duty
//   0x28 VERSION  RO  2. Reads 0 without PANEL and BL (first version)
//
// CMD writes while the FIFO is full are dropped; it holds 64 entries.
//
// After configuration the panel is held in reset with the backlight off, and
// an abort does not touch either. The PWM period is 255 * BL_PRESCALE clocks,
// 1 kHz at 50 MHz.

`timescale 1ns/1ps
`default_nettype none

module lcd_spi_tx #(
    parameter FIFO_AW     = 6,
    parameter BL_PRESCALE = 196
) (
    input  wire        aclk,
    input  wire        aresetn,

    input  wire [5:0]  s_axi_awaddr,
    input  wire        s_axi_awvalid,
    output wire        s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wvalid,
    output wire        s_axi_wready,
    output wire [1:0]  s_axi_bresp,
    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [5:0]  s_axi_araddr,
    input  wire        s_axi_arvalid,
    output wire        s_axi_arready,
    output reg  [31:0] s_axi_rdata,
    output wire [1:0]  s_axi_rresp,
    output reg         s_axi_rvalid,
    input  wire        s_axi_rready,

    input  wire [31:0] s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    output reg         scl,
    output reg         sda,
    output reg         dc,
    output reg         lcd_rst_n,
    output reg         lcd_bl,
    output wire        irq
);
    // ---- registers -----------------------------------------------------
    reg [7:0]  t_low, t_high;
    reg [19:0] left;
    reg        irq_done, irq_en, job;

    wire wr = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid;
    wire rd = s_axi_arvalid && !s_axi_rvalid;
    assign s_axi_awready = wr;
    assign s_axi_wready  = wr;
    assign s_axi_arready = rd;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_rresp   = 2'b00;
    wire [3:0] wa = s_axi_awaddr[5:2];
    wire abort = wr && wa == 4'd7 && s_axi_wdata[0];

    // ---- command FIFO --------------------------------------------------
    reg [8:0] fifo [0:(1 << FIFO_AW) - 1];
    reg [FIFO_AW:0] wp, rp;
    wire [FIFO_AW:0] level = wp - rp;
    wire f_empty = (wp == rp);
    wire f_full  = level[FIFO_AW];
    wire push    = wr && wa == 4'd2 && !f_full;
    wire [8:0] f_out = fifo[rp[FIFO_AW-1:0]];
    always @(posedge aclk) if (push) fifo[wp[FIFO_AW-1:0]] <= s_axi_wdata[8:0];

    // ---- stream word to bytes, lowest address first --------------------
    reg [31:0] word;
    reg [2:0]  word_n;                       // bytes left in word
    assign s_axis_tready = (word_n == 0) && (left != 0);

    // ---- shifter -------------------------------------------------------
    reg [7:0] sh;
    reg [2:0] bitn;
    reg [7:0] cnt;
    reg       run;                           // a byte is on the wire
    wire end_low  = run && !scl && cnt == t_low;
    wire end_high = run &&  scl && cnt == t_high;
    wire last     = end_high && bitn == 0;
    wire slot     = !run || last;            // free to load the next byte

    wire take_cmd = slot && !f_empty;
    wire take_pix = slot && f_empty && word_n != 0 && left != 0;
    wire busy     = run || !f_empty || left != 0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            {scl, sda, dc, run} <= 4'b1010;
            sh <= 0; bitn <= 0; cnt <= 0; rp <= 0; wp <= 0;
            word <= 0; word_n <= 0; left <= 0;
            t_low <= 8'd1; t_high <= 8'd1;
            irq_done <= 0; irq_en <= 0; job <= 0;
        end else begin
            if (push) wp <= wp + 1'b1;

            // bit timing
            cnt <= cnt + 1'b1;
            if (end_low) begin
                scl <= 1'b1; cnt <= 0;
            end
            if (end_high && !last) begin
                scl <= 1'b0; cnt <= 0;
                sda <= sh[6]; sh <= {sh[6:0], 1'b0}; bitn <= bitn - 1'b1;
            end
            if (slot) begin
                cnt <= 0;
                if (take_cmd || take_pix) begin
                    run <= 1'b1; scl <= 1'b0; bitn <= 3'd7;
                    dc  <= take_cmd ? f_out[8]   : 1'b1;
                    sh  <= take_cmd ? f_out[7:0] : word[7:0];
                    sda <= take_cmd ? f_out[7]   : word[7];
                end else
                    run <= 1'b0;             // SCL stays high
            end
            if (take_cmd) rp <= rp + 1'b1;

            // pixel source
            if (take_pix) begin
                word <= word >> 8; word_n <= word_n - 1'b1; left <= left - 1'b1;
            end
            if (s_axis_tready && s_axis_tvalid) begin
                word <= s_axis_tdata; word_n <= 3'd4;
            end
            if (left == 0) word_n <= 0;      // padding in the last word

            // completion
            if (job && !busy) begin
                job <= 1'b0; irq_done <= 1'b1;
            end

            if (wr) case (wa)
                4'd1: begin t_low <= s_axi_wdata[7:0]; t_high <= s_axi_wdata[15:8]; end
                4'd3: begin left <= s_axi_wdata[19:0]; job <= 1'b1; end
                4'd5: begin
                    if (s_axi_wdata[0]) irq_done <= 1'b0;
                    irq_en <= s_axi_wdata[8];
                end
                default: ;
            endcase
            if (abort) begin
                rp <= wp; left <= 0; word_n <= 0; job <= 1'b0;
            end
        end
    end
    assign irq = irq_done && irq_en;

    // ---- panel reset and backlight --------------------------------------
    reg [7:0] bl_level, bl_cnt;              // bl_cnt runs 0..254
    reg [$clog2(BL_PRESCALE)-1:0] bl_div;
    wire bl_tick = (bl_div == BL_PRESCALE - 1);
    always @(posedge aclk) begin
        if (!aresetn) begin
            lcd_rst_n <= 1'b0; lcd_bl <= 1'b0;
            bl_level <= 0; bl_cnt <= 0; bl_div <= 0;
        end else begin
            bl_div <= bl_tick ? 0 : bl_div + 1'b1;
            if (bl_tick) bl_cnt <= (bl_cnt == 8'd254) ? 8'd0 : bl_cnt + 1'b1;
            lcd_bl <= (bl_cnt < bl_level);
            if (wr && wa == 4'd8) lcd_rst_n <= s_axi_wdata[0];
            if (wr && wa == 4'd9) bl_level  <= s_axi_wdata[7:0];
        end
    end

    // ---- AXI4-Lite responses -------------------------------------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_bvalid <= 0; s_axi_rvalid <= 0; s_axi_rdata <= 0;
        end else begin
            if (wr) s_axi_bvalid <= 1'b1;
            else if (s_axi_bready) s_axi_bvalid <= 1'b0;
            if (rd) begin
                s_axi_rvalid <= 1'b1;
                case (s_axi_araddr[5:2])
                    4'd0: s_axi_rdata <= 32'h4C534354;
                    4'd1: s_axi_rdata <= {16'd0, t_high, t_low};
                    4'd4: s_axi_rdata <= {16'd0, {(7-FIFO_AW){1'b0}}, level,
                                          5'd0, f_empty, f_full, busy};
                    4'd5: s_axi_rdata <= {23'd0, irq_en, 7'd0, irq_done};
                    4'd6: s_axi_rdata <= {12'd0, left};
                    4'd8: s_axi_rdata <= {31'd0, lcd_rst_n};
                    4'd9: s_axi_rdata <= {24'd0, bl_level};
                    4'd10: s_axi_rdata <= 32'd2;
                    default: s_axi_rdata <= 32'd0;
                endcase
            end else if (s_axi_rready) s_axi_rvalid <= 1'b0;
        end
    end

    wire unused = &{1'b0, s_axi_wstrb, s_axis_tlast, s_axi_awaddr[1:0], s_axi_araddr[1:0]};
endmodule
`default_nettype wire
