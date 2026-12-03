

module buildc_pixel_adapter #(
    parameter integer FIFO_ADDR_WIDTH = 10
) (
    input logic async_reset_n,
    input logic cam_clk, cam_frame_start, cam_frame_end, cam_frame_error,
    input logic cam_pixel_valid,
    input logic [15:0] cam_pixel_data,
    output wire fifo_full, fifo_overflow,
    input logic mem_clk,
    output logic writer_frame_start, writer_frame_end, writer_frame_abort,
    output wire writer_pixel_valid,
    output wire [15:0] writer_pixel_data,
    input logic writer_pixel_ready, writer_busy, writer_frame_error,
    output logic adapter_error,
    output wire overflow_seen,
    output wire [FIFO_ADDR_WIDTH:0] fifo_level
);
    localparam logic [1:0] PIXEL = 2'b00, SOF = 2'b01, EOF_TOKEN = 2'b10;
    logic [1:0] cam_reset_pipe, mem_reset_pipe;
    wire cam_reset_n = cam_reset_pipe[1];
    wire mem_reset_n = mem_reset_pipe[1];
    wire fifo_write_enable = cam_reset_n &&
                             (cam_frame_start || cam_frame_end || cam_pixel_valid);
    wire [17:0] fifo_write_data = cam_frame_start ? {SOF, 16'd0} :
                       cam_frame_end ? {EOF_TOKEN, 15'd0, cam_frame_error} :
                                      {PIXEL, cam_pixel_data};
    wire fifo_empty, fifo_read_valid;
    wire [17:0] fifo_read_data;
    logic read_pending, held_valid, frame_open, quarantined;
    logic [17:0] held_token;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *)
    logic overflow_sync1, overflow_sync2;
    wire bad_stream = quarantined || overflow_sync2;
    assign overflow_seen=overflow_sync2;
    logic token_consumed;
    wire fifo_read_enable = !fifo_empty && !read_pending &&
                            (!held_valid || token_consumed);

    assign writer_pixel_valid = held_valid && held_token[17:16] == PIXEL &&
                                frame_open && writer_busy && !bad_stream;
    assign writer_pixel_data = held_token[15:0];

    always_comb begin
        token_consumed = 1'b0;
        if (held_valid) begin
            if (bad_stream)
                token_consumed = 1'b1;
            else case (held_token[17:16])
                SOF: token_consumed = !writer_busy;
                PIXEL: token_consumed = !frame_open ||
                                       (writer_busy && writer_pixel_ready);
                EOF_TOKEN: token_consumed = !frame_open || writer_busy;
                default: token_consumed = 1'b1;
            endcase
        end
    end

    buildc_async_fifo_gray #(.DATA_WIDTH(18), .ADDR_WIDTH(FIFO_ADDR_WIDTH)) pixel_fifo (
        .async_reset_n, .wr_clk(cam_clk), .wr_en(fifo_write_enable),
        .wr_data(fifo_write_data), .full(fifo_full), .wr_overflow(fifo_overflow),
        .rd_clk(mem_clk), .rd_en(fifo_read_enable), .rd_data(fifo_read_data),
        .rd_valid(fifo_read_valid), .empty(fifo_empty), .rd_occupancy(fifo_level)
    );

    always_ff @(posedge cam_clk or negedge async_reset_n)
        if (!async_reset_n) cam_reset_pipe <= '0;
        else cam_reset_pipe <= {cam_reset_pipe[0], 1'b1};
    always_ff @(posedge mem_clk or negedge async_reset_n)
        if (!async_reset_n) mem_reset_pipe <= '0;
        else mem_reset_pipe <= {mem_reset_pipe[0], 1'b1};

    always_ff @(posedge mem_clk or negedge mem_reset_n) begin
        if (!mem_reset_n) begin
            overflow_sync1 <= 1'b0;
            overflow_sync2 <= 1'b0;
        end else begin
            overflow_sync1 <= fifo_overflow;
            overflow_sync2 <= overflow_sync1;
        end
    end

    always_ff @(posedge mem_clk or negedge mem_reset_n) begin
        if (!mem_reset_n) begin
            read_pending <= 1'b0;
            held_valid <= 1'b0;
            held_token <= '0;
            frame_open <= 1'b0;
            quarantined <= 1'b0;
            writer_frame_start <= 1'b0;
            writer_frame_end <= 1'b0;
            writer_frame_abort <= 1'b0;
            adapter_error <= 1'b0;
        end else begin
            writer_frame_start <= 1'b0;
            writer_frame_end <= 1'b0;
            writer_frame_abort <= 1'b0;
            if (fifo_read_enable) read_pending <= 1'b1;
            if (token_consumed) held_valid <= 1'b0;
            if (fifo_read_valid) begin
                read_pending <= 1'b0;
                held_valid <= 1'b1;
                held_token <= fifo_read_data;
            end

            if (bad_stream) begin
                quarantined <= 1'b1;
                adapter_error <= 1'b1;
                frame_open <= 1'b0;
                if (writer_busy) writer_frame_abort <= 1'b1;
            end else if (held_valid) begin
                case (held_token[17:16])
                    SOF: begin
                        if (writer_busy && frame_open) begin

                            writer_frame_abort <= 1'b1;
                            adapter_error <= 1'b1;
                        end else if (token_consumed) begin
                            writer_frame_start <= 1'b1;
                            frame_open <= 1'b1;
                        end
                    end
                    EOF_TOKEN: if (token_consumed && frame_open) begin
                        writer_frame_end <= 1'b1;
                        writer_frame_abort <= held_token[0];
                        frame_open <= 1'b0;
                        if (held_token[0]) adapter_error <= 1'b1;
                    end
                    PIXEL: begin end
                    default: begin
                        writer_frame_abort <= writer_busy;
                        frame_open <= 1'b0;
                        adapter_error <= 1'b1;
                    end
                endcase
            end
            if (writer_frame_error) adapter_error <= 1'b1;
        end
    end

    // synthesis translate_off
    always @(posedge cam_clk)
        if (cam_reset_n &&
            ((cam_frame_start && cam_frame_end) ||
             (cam_frame_start && cam_pixel_valid) ||
             (cam_frame_end && cam_pixel_valid)))
            $fatal(1, "Camera events must be mutually exclusive");
    // synthesis translate_on
endmodule
