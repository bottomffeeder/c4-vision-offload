

module avalon_rgb565_frame_writer #(
    parameter integer IMG_WIDTH = 640,
    parameter integer IMG_HEIGHT = 480,
    parameter integer ADDR_BITS = 24,
    parameter logic [ADDR_BITS-1:0] FRAME_BASE_WORD = 'h080000
) (
    input logic clk, reset_n, frame_start, frame_end, frame_abort,
    input logic pixel_valid,
    input logic [15:0] pixel_data,
    output logic pixel_ready, busy, frame_done, frame_valid, frame_error,
    output wire [ADDR_BITS-1:0] av_address,
    output wire av_write,
    output wire [1:0] av_byteenable,
    output wire [15:0] av_writedata,
    input logic av_waitrequest,
    output wire [31:0] received_pixels, committed_pixels,
    output wire pending_write, ending_frame, aborting_frame
);

    localparam logic [63:0] FRAME_PIXELS = 64'(IMG_WIDTH) * 64'(IMG_HEIGHT);
    localparam integer COUNT_BITS = $clog2(FRAME_PIXELS + 1);
    logic [COUNT_BITS-1:0] received, written;
    logic pending, ending, aborting;
    logic [ADDR_BITS-1:0] pending_address;
    logic [15:0] pending_data;
    wire av_fire = pending && !av_waitrequest;
    wire pixel_fire = pixel_valid && pixel_ready;
    assign received_pixels=32'(received);
    assign committed_pixels=32'(written);
    assign pending_write=pending;
    assign ending_frame=ending;
    assign aborting_frame=aborting;

    assign av_write = pending;
    assign av_address = pending_address;
    assign av_writedata = pending_data;
    assign av_byteenable = 2'b11;
    always_comb begin

        pixel_ready = busy && !ending && !aborting && !frame_abort &&
                      ((received == FRAME_PIXELS) || !pending || !av_waitrequest);
    end

    initial begin
        if (IMG_WIDTH < 1 || IMG_HEIGHT < 1 || ADDR_BITS < 1 || ADDR_BITS > 32)
            $fatal(1, "Invalid frame-writer parameters");
        if (64'(FRAME_BASE_WORD) + 64'(FRAME_PIXELS) > (64'd1 << ADDR_BITS))
            $fatal(1, "Frame buffer exceeds address space");
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            received <= '0;
            written <= '0;
            pending <= 1'b0;
            pending_address <= FRAME_BASE_WORD;
            pending_data <= '0;
            ending <= 1'b0;
            aborting <= 1'b0;
            busy <= 1'b0;
            frame_done <= 1'b0;
            frame_valid <= 1'b0;
            frame_error <= 1'b0;
        end else begin
            frame_done <= 1'b0;
            if (av_fire) begin
                pending <= 1'b0;
                written <= written + 1'b1;
            end
            if (frame_start) begin
                if (busy) begin
                    frame_error <= 1'b1;
                    aborting <= 1'b1;
                end else begin
                    received <= '0;
                    written <= '0;
                    ending <= 1'b0;
                    aborting <= 1'b0;
                    busy <= 1'b1;
                    frame_valid <= 1'b0;
                    frame_error <= 1'b0;
                end
            end
            if (pixel_fire) begin
                if (received < FRAME_PIXELS) begin
                    pending_address <= FRAME_BASE_WORD + received;
                    pending_data <= pixel_data;
                    pending <= 1'b1;
                    received <= received + 1'b1;
                end else begin
                    frame_error <= 1'b1;
                end
            end
            if (busy && frame_end)
                ending <= 1'b1;
            if (busy && frame_abort) begin
                aborting <= 1'b1;
                frame_error <= 1'b1;
            end

            if (busy && (ending || aborting) && !pending) begin
                busy <= 1'b0;
                frame_done <= 1'b1;
                frame_valid <= !aborting && !frame_abort && !frame_start &&
                               !frame_error && received == FRAME_PIXELS &&
                               written == FRAME_PIXELS;
                if (aborting || frame_abort || frame_start ||
                    received != FRAME_PIXELS || written != FRAME_PIXELS)
                    frame_error <= 1'b1;
            end
        end
    end
endmodule
