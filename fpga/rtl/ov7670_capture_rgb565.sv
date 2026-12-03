

module ov7670_capture_rgb565 #(
    parameter logic VSYNC_ACTIVE_LEVEL = 1'b0,
    parameter integer FRAME_WIDTH = 640,
    parameter integer FRAME_HEIGHT = 480,
    parameter bit CHECK_GEOMETRY = 1'b1,
    parameter bit USE_SAMPLE_ENABLE = 1'b0
) (
    input logic pclk, reset_n, vsync, href,
    input wire sample_enable,
    input logic [7:0] data,
    output logic frame_start, frame_end, line_start, pixel_valid,
    output logic [15:0] pixel_rgb565,
    output logic frame_error,
    output logic [7:0] frame_error_flags,

    output wire [127:0] frame_byte_detail
);
    localparam integer COL_BITS = $clog2(FRAME_WIDTH + 2);
    localparam integer ROW_BITS = $clog2(FRAME_HEIGHT + 2);
    logic vsync_d, href_d, saw_sync, frame_open, byte_phase;
    logic [7:0] high_byte;
    logic [COL_BITS-1:0] line_pixels;
    logic [ROW_BITS-1:0] lines_seen;
    wire in_sync = (vsync == VSYNC_ACTIVE_LEVEL);
    wire take_sample = !USE_SAMPLE_ENABLE || sample_enable;
    wire line_fall = href_d && !href;
    wire bad_line = byte_phase ||
                    (CHECK_GEOMETRY && line_pixels != FRAME_WIDTH);
    wire [ROW_BITS:0] completed_lines = {1'b0, lines_seen} + line_fall;
    logic [31:0] sampled_line_bytes, sampled_tail;
    logic [31:0] first_odd_line, first_odd_bytes, odd_lines, first_odd_tail;
    assign frame_byte_detail={first_odd_line,first_odd_bytes,odd_lines,first_odd_tail};

    always_ff @(posedge pclk or negedge reset_n) begin
        if (!reset_n) begin
            sampled_line_bytes<=0;sampled_tail<=0;
            first_odd_line<=32'hffffffff;first_odd_bytes<=0;odd_lines<=0;first_odd_tail<=0;
        end else if (take_sample) begin
        if (!in_sync && vsync_d==VSYNC_ACTIVE_LEVEL && saw_sync) begin
            sampled_line_bytes<=0;sampled_tail<=0;
            first_odd_line<=32'hffffffff;first_odd_bytes<=0;odd_lines<=0;first_odd_tail<=0;
        end else if (frame_open) begin
            if (line_fall && byte_phase) begin
                if (odd_lines==0) begin
                    first_odd_line<=32'(lines_seen);
                    first_odd_bytes<=sampled_line_bytes;
                    first_odd_tail<=sampled_tail;
                end
                if (!(&odd_lines)) odd_lines<=odd_lines+1'b1;
            end
            if (!in_sync && href) begin
                if (!href_d) begin
                    sampled_line_bytes<=1;
                    sampled_tail<={24'd0,data};
                end else begin
                    if (!(&sampled_line_bytes)) sampled_line_bytes<=sampled_line_bytes+1'b1;
                    sampled_tail<={sampled_tail[23:0],data};
                end
            end else if (!href) sampled_line_bytes<=0;
        end
        end
    end

    initial begin
        if (FRAME_WIDTH < 1 || FRAME_HEIGHT < 1)
            $fatal(1, "Capture geometry must be positive");
    end

    always_ff @(posedge pclk or negedge reset_n) begin
        if (!reset_n) begin
            vsync_d <= ~VSYNC_ACTIVE_LEVEL;
            href_d <= 1'b0;
            saw_sync <= 1'b0;
            frame_open <= 1'b0;
            byte_phase <= 1'b0;
            high_byte <= '0;
            line_pixels <= '0;
            lines_seen <= '0;
            frame_start <= 1'b0;
            frame_end <= 1'b0;
            line_start <= 1'b0;
            pixel_valid <= 1'b0;
            pixel_rgb565 <= '0;
            frame_error <= 1'b0; frame_error_flags <= 0;
        end else begin
            frame_start <= 1'b0;
            frame_end <= 1'b0;
            line_start <= 1'b0;
            pixel_valid <= 1'b0;

            if (take_sample) begin
            vsync_d <= vsync;
            href_d <= href;
            if (in_sync) begin
                saw_sync <= 1'b1;
                byte_phase <= 1'b0;
                if (frame_open) begin
                    frame_open <= 1'b0;
                    frame_end <= 1'b1;
                    frame_error <= frame_error || byte_phase || href ||
                        (line_fall && bad_line) ||
                        (CHECK_GEOMETRY && completed_lines != FRAME_HEIGHT);
                    frame_error_flags <= frame_error_flags |
                        {CHECK_GEOMETRY && completed_lines!=FRAME_HEIGHT,href,byte_phase,
                         2'b00,CHECK_GEOMETRY && line_fall && line_pixels!=FRAME_WIDTH,
                         line_fall && byte_phase,1'b0};
                end
            end else if (vsync_d == VSYNC_ACTIVE_LEVEL && saw_sync) begin
                frame_open <= 1'b1;
                frame_start <= 1'b1;
                frame_error <= href;
                frame_error_flags <= {7'd0,href};
                line_pixels <= '0;
                lines_seen <= '0;
                byte_phase <= 1'b0;
            end else if (frame_open) begin
                if (line_fall) begin
                    if (bad_line) begin
                        frame_error <= 1'b1;
                        if (byte_phase) frame_error_flags[1]<=1;
                        if (CHECK_GEOMETRY && line_pixels!=FRAME_WIDTH) frame_error_flags[2]<=1;
                    end
                    if (lines_seen < FRAME_HEIGHT + 1)
                        lines_seen <= lines_seen + 1'b1;
                end
                if (!href) begin
                    byte_phase <= 1'b0;
                end else begin
                    if (!href_d) begin
                        line_start <= 1'b1;
                        line_pixels <= '0;
                        if (CHECK_GEOMETRY && lines_seen >= FRAME_HEIGHT) begin
                            frame_error <= 1'b1; frame_error_flags[3]<=1;
                        end
                    end
                    if (!byte_phase) begin
                        high_byte <= data;
                        byte_phase <= 1'b1;
                    end else begin
                        pixel_rgb565 <= {high_byte, data};
                        pixel_valid <= 1'b1;
                        byte_phase <= 1'b0;
                        if (line_pixels < FRAME_WIDTH + 1)
                            line_pixels <= line_pixels + 1'b1;
                        if (CHECK_GEOMETRY && line_pixels >= FRAME_WIDTH) begin
                            frame_error <= 1'b1; frame_error_flags[4]<=1;
                        end
                    end
                end
            end else begin
                byte_phase <= 1'b0;
            end
            end
        end
    end
endmodule
