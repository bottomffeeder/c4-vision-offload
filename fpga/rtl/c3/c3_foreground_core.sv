
module c3_foreground_core #(
    parameter integer IMG_WIDTH = 640, IMG_HEIGHT = 480,
    parameter integer X_BITS = 10, Y_BITS = 9, COUNT_BITS = 19,
    parameter integer MIN_FOREGROUND_PIXELS = 100,
    parameter integer PROJECTION_ROW_MINIMUM=8, PROJECTION_COLUMN_MINIMUM=8, ROI_MARGIN=16
) (
    input logic clk, reset_n,
    input logic frame_start, pixel_valid, frame_end, frame_error,
    input logic signed [8:0] luma_difference,
    input logic signed [8:0] brightness_shift,
    input logic [X_BITS-1:0] x,
    input logic [Y_BITS-1:0] y,
    output logic roi_valid, result_valid, result_frame_valid,
    output logic [X_BITS-1:0] roi_x_min, roi_x_max,
    output logic [Y_BITS-1:0] roi_y_min, roi_y_max,
    output logic [COUNT_BITS-1:0] foreground_count,
    output wire pixel_ready,
    output wire projection_fallback,
    output wire [15:0] qualified_rows, qualified_columns,
    output logic [X_BITS-1:0] raw_roi_x_min, raw_roi_x_max,
    output logic [Y_BITS-1:0] raw_roi_y_min, raw_roi_y_max
);

    logic diff_valid, foreground;
    logic [X_BITS-1:0] x_d2;
    logic [Y_BITS-1:0] y_d2;
    logic [2:0] sof_pipe, eof_pipe, error_pipe;
    wire projection_ready;
    wire accepted_pixel = pixel_valid && pixel_ready;
    logic raw_roi_valid, raw_result_valid, raw_frame_valid;
    logic [COUNT_BITS-1:0] raw_foreground_count;
    assign pixel_ready = projection_ready && !frame_start;

    generate begin:same_coordinate_comparison
    logic signed [8:0] luma_difference_d;
    logic signed [8:0] brightness_shift_d;
    wire signed [9:0] signed_difference = $signed({luma_difference_d[8],luma_difference_d}) -
        $signed({brightness_shift_d[8],brightness_shift_d});
    wire [9:0] difference = signed_difference[9] ? $unsigned(-signed_difference) : $unsigned(signed_difference);
    logic valid_d;
    logic [X_BITS-1:0] x_d1;
    logic [Y_BITS-1:0] y_d1;
    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            valid_d <= 0; diff_valid <= 0; foreground <= 0;
            sof_pipe <= '0; eof_pipe <= '0; error_pipe <= '0;
        end else begin
            valid_d <= accepted_pixel;
            diff_valid <= valid_d;
            foreground <= valid_d && difference >= 10'd32;
            sof_pipe <= {sof_pipe[1:0], frame_start};
            eof_pipe <= {eof_pipe[1:0], frame_end};
            error_pipe <= {error_pipe[1:0], frame_error};
        end
    end

    always_ff @(posedge clk) begin
        luma_difference_d <= luma_difference;
        brightness_shift_d <= brightness_shift;
        x_d1 <= x; x_d2 <= x_d1; y_d1 <= y; y_d2 <= y_d1;
    end
    end endgenerate
    wire accumulated_start = sof_pipe[2];
    wire accumulated_end = eof_pipe[2];
    wire accumulated_error = error_pipe[2];

    wire morph_valid, cleaned_foreground;
    wire [X_BITS-1:0] morph_x;
    wire [Y_BITS-1:0] morph_y;
    wire [X_BITS-1:0] center_x = (morph_x >= 2) ? morph_x-1'b1 : '0;
    wire [Y_BITS-1:0] center_y = (morph_y >= 2) ? morph_y-1'b1 : '0;
    binary_morph3x3 #(.IMG_WIDTH(IMG_WIDTH), .X_BITS(X_BITS), .Y_BITS(Y_BITS),
                      .OP_ERODE(1'b1)) morph_stage (
        .clk, .reset_n, .pixel_valid(diff_valid), .mask_in(foreground),
        .x(x_d2), .y(y_d2), .valid_out(morph_valid),
        .mask_out(cleaned_foreground), .x_out(morph_x), .y_out(morph_y)
    );

    generate begin:projection_bounds
        foreground_projection_box #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT),
            .X_BITS(X_BITS),.Y_BITS(Y_BITS),.COUNT_BITS(COUNT_BITS),
            .ROW_MINIMUM(PROJECTION_ROW_MINIMUM),.COLUMN_MINIMUM(PROJECTION_COLUMN_MINIMUM),
            .ROI_MARGIN(ROI_MARGIN)) bounds_stage (
            .clk,.reset_n,.frame_start(accumulated_start),
            .mask_valid(morph_valid),.mask_in(cleaned_foreground),.raster_x(morph_x),
            .center_x,.center_y,.raw_result_valid,.raw_frame_valid,.raw_roi_valid,
            .raw_x_min(raw_roi_x_min),.raw_x_max(raw_roi_x_max),
            .raw_y_min(raw_roi_y_min),.raw_y_max(raw_roi_y_max),.raw_count(raw_foreground_count),
            .input_ready(projection_ready),.result_valid,.result_frame_valid,.roi_valid,
            .raw_fallback(projection_fallback),.roi_x_min,.roi_x_max,.roi_y_min,.roi_y_max,
            .foreground_count,.qualified_rows,.qualified_columns);
    end endgenerate

    logic [X_BITS-1:0] min_x, max_x, next_min_x, next_max_x;
    logic [Y_BITS-1:0] min_y, max_y, next_min_y, next_max_y;
    logic [COUNT_BITS-1:0] count, next_count;
    logic have, active, next_have, next_active;

    initial begin
        if (X_BITS < 1 || Y_BITS < 1 || X_BITS > 32 || Y_BITS > 32 ||
            COUNT_BITS < 1 || COUNT_BITS > 32 || MIN_FOREGROUND_PIXELS < 1 ||
            64'(MIN_FOREGROUND_PIXELS) > ((64'd1 << COUNT_BITS)-1))
            $fatal(1, "Invalid ROI geometry/count parameters");
    end

    always_comb begin
        next_min_x = min_x; next_max_x = max_x;
        next_min_y = min_y; next_max_y = max_y;
        next_count = count; next_have = have; next_active = active;
        if (accumulated_start) begin
            next_min_x = '1; next_min_y = '1;
            next_max_x = '0; next_max_y = '0;
            next_count = '0; next_have = 0; next_active = 1;
        end
        if (next_active && morph_valid && cleaned_foreground) begin
            if (!next_have) begin
                next_min_x = center_x; next_max_x = center_x;
                next_min_y = center_y; next_max_y = center_y;
            end else begin
                if (center_x < next_min_x) next_min_x = center_x;
                if (center_x > next_max_x) next_max_x = center_x;
                if (center_y < next_min_y) next_min_y = center_y;
                if (center_y > next_max_y) next_max_y = center_y;
            end
            next_have = 1;
            if (!(&next_count)) next_count = next_count+1'b1;
        end
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            min_x <= '1; min_y <= '1; max_x <= '0; max_y <= '0;
            count <= '0; have <= 0; active <= 0;
            raw_roi_valid <= 0; raw_result_valid <= 0; raw_frame_valid <= 0;
            raw_roi_x_min <= '0; raw_roi_x_max <= '0; raw_roi_y_min <= '0; raw_roi_y_max <= '0;
            raw_foreground_count <= '0;
        end else begin
            min_x <= next_min_x; max_x <= next_max_x;
            min_y <= next_min_y; max_y <= next_max_y;
            count <= next_count; have <= next_have; active <= next_active;
            raw_roi_valid <= 0; raw_result_valid <= 0;
            if (accumulated_end) begin
                raw_result_valid <= 1;
                raw_frame_valid <= next_active && !accumulated_error;
                active <= 0;
                raw_foreground_count <= next_active ? next_count : '0;
                if (next_active && !accumulated_error && next_have &&
                    next_count >= MIN_FOREGROUND_PIXELS) begin
                    raw_roi_valid <= 1;
                    raw_roi_x_min <= next_min_x; raw_roi_x_max <= next_max_x;
                    raw_roi_y_min <= next_min_y; raw_roi_y_max <= next_max_y;
                end else begin
                    raw_roi_x_min <= '0; raw_roi_x_max <= '0; raw_roi_y_min <= '0; raw_roi_y_max <= '0;
                end
            end
        end
    end
endmodule
