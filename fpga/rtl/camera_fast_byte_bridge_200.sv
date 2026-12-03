

module camera_fast_byte_bridge_200 (
    input wire clk_50, sample_clk, pll_locked, board_reset_n, capture_reset_n,
    input wire camera_pclk, camera_href, camera_vsync,
    input wire [7:0] camera_data,
    output wire byte_valid, sampled_href, sampled_vsync,
    output wire [7:0] sampled_data,
    output logic overflow_seen
);
    wire sample_reset_n;

    wire sampling_async_reset_n=board_reset_n && pll_locked;
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic capture_ready_meta,capture_ready_sync;

    always_ff @(posedge sample_clk or negedge sample_reset_n) begin
        if(!sample_reset_n) begin capture_ready_meta<=0;capture_ready_sync<=0;end
        else begin capture_ready_meta<=capture_reset_n;capture_ready_sync<=capture_ready_meta;end
    end
    reset_sync sample_reset (
        .clk(sample_clk), .async_reset_n(sampling_async_reset_n),
        .reset_n(sample_reset_n));
    wire sample_valid, sample_href, sample_vsync;
    wire [7:0] sample_data;
    camera_board_sampler sampler (
        .clk(sample_clk), .reset_n(sample_reset_n),
        .camera_pclk, .camera_href, .camera_vsync, .camera_data,
        .byte_valid(sample_valid), .sampled_href(sample_href),
        .sampled_vsync(sample_vsync), .sampled_data(sample_data));
    wire fifo_full, fifo_empty, fifo_valid, fifo_overflow;
    wire [9:0] fifo_data;
    async_fifo_gray_fast #(.DATA_WIDTH(10), .ADDR_WIDTH(5), .WR_GRAY_HALF_CYCLE(1)) byte_fifo (
        .async_reset_n(sampling_async_reset_n),
        .wr_clk(sample_clk), .wr_en(sample_valid && sample_reset_n && capture_ready_sync),
        .wr_data({sample_vsync,sample_href,sample_data}),
        .full(fifo_full), .wr_overflow(fifo_overflow),
        .rd_clk(clk_50), .rd_en(!fifo_empty), .rd_data(fifo_data),
        .rd_valid(fifo_valid), .empty(fifo_empty));
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic overflow_meta, overflow_sync;
    always_ff @(posedge clk_50 or negedge capture_reset_n) begin
        if (!capture_reset_n) begin
            overflow_meta<=0; overflow_sync<=0; overflow_seen<=0;
        end else begin
            overflow_meta<=fifo_overflow; overflow_sync<=overflow_meta;
            if (overflow_sync) overflow_seen<=1;
        end
    end

    assign byte_valid=fifo_valid && !overflow_seen;
    assign {sampled_vsync,sampled_href,sampled_data}=fifo_data;
endmodule
