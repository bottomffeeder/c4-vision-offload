

module foreground_projection_box #(
    parameter integer IMG_WIDTH=640, IMG_HEIGHT=480,
    parameter integer X_BITS=10, Y_BITS=9, COUNT_BITS=19,
    parameter integer ROW_MINIMUM=8, COLUMN_MINIMUM=8, ROI_MARGIN=16
) (
    input logic clk, reset_n, frame_start,
    input logic mask_valid, mask_in,
    input logic [X_BITS-1:0] raster_x, center_x,
    input logic [Y_BITS-1:0] center_y,
    input logic raw_result_valid, raw_frame_valid, raw_roi_valid,
    input logic [X_BITS-1:0] raw_x_min, raw_x_max,
    input logic [Y_BITS-1:0] raw_y_min, raw_y_max,
    input logic [COUNT_BITS-1:0] raw_count,
    output wire input_ready,
    output logic result_valid, result_frame_valid, roi_valid, raw_fallback,
    output logic [X_BITS-1:0] roi_x_min, roi_x_max,
    output logic [Y_BITS-1:0] roi_y_min, roi_y_max,
    output logic [COUNT_BITS-1:0] foreground_count,
    output logic [15:0] qualified_rows, qualified_columns
);
    localparam integer ROW_BITS=$clog2(IMG_WIDTH+1);
    localparam integer COL_BITS=$clog2(IMG_HEIGHT+1);
    typedef enum logic [2:0] {IDLE, CLEAR, COLLECT, DRAIN, SCAN_READ, SCAN_EVAL} state_t;
    state_t state;
    (* ramstyle="M9K" *) logic [COL_BITS-1:0] columns [0:IMG_WIDTH-1];
    logic [COL_BITS-1:0] column_read;
    logic [X_BITS-1:0] clear_x, scan_x, write_x;
    logic column_pending;
    logic [1:0] drain_left;
    logic [ROW_BITS-1:0] row_count;
    logic have_rows, have_columns;
    logic [Y_BITS-1:0] projected_y_min, projected_y_max;
    logic [X_BITS-1:0] projected_x_min, projected_x_max;
    logic saved_frame_valid, saved_roi_valid;
    logic [X_BITS-1:0] saved_x_min, saved_x_max;
    logic [Y_BITS-1:0] saved_y_min, saved_y_max;
    logic [COUNT_BITS-1:0] saved_count;
    wire accept_foreground=state==COLLECT && mask_valid && mask_in;
    wire [ROW_BITS:0] final_row_count={1'b0,row_count}+{{ROW_BITS{1'b0}},accept_foreground};
    wire qualified_column=column_read>=COLUMN_MINIMUM;
    wire final_have_columns=have_columns || qualified_column;
    wire [X_BITS-1:0] final_x_min=have_columns ? projected_x_min : scan_x;
    wire [X_BITS-1:0] final_x_max=qualified_column ? scan_x : projected_x_max;
    wire supported=have_rows && final_have_columns;
    wire column_read_enable=accept_foreground || state==SCAN_READ;
    wire [X_BITS-1:0] column_read_address=accept_foreground ? center_x : scan_x;
    wire column_write_enable=state==CLEAR || column_pending;
    wire [X_BITS-1:0] column_write_address=state==CLEAR ? clear_x : write_x;
    wire [COL_BITS-1:0] column_write_data=state==CLEAR ? COL_BITS'(0) : column_read+1'b1;
    assign input_ready=state==COLLECT && !frame_start;

    function automatic logic [X_BITS-1:0] pad_x_min(input logic [X_BITS-1:0] value);
        return value>ROI_MARGIN ? value-X_BITS'(ROI_MARGIN) : X_BITS'(0);
    endfunction
    function automatic logic [X_BITS-1:0] pad_x_max(input logic [X_BITS-1:0] value);
        return (integer'(value)+ROI_MARGIN>=IMG_WIDTH-1) ? X_BITS'(IMG_WIDTH-1) : value+X_BITS'(ROI_MARGIN);
    endfunction
    function automatic logic [Y_BITS-1:0] pad_y_min(input logic [Y_BITS-1:0] value);
        return value>ROI_MARGIN ? value-Y_BITS'(ROI_MARGIN) : Y_BITS'(0);
    endfunction
    function automatic logic [Y_BITS-1:0] pad_y_max(input logic [Y_BITS-1:0] value);
        return (integer'(value)+ROI_MARGIN>=IMG_HEIGHT-1) ? Y_BITS'(IMG_HEIGHT-1) : value+Y_BITS'(ROI_MARGIN);
    endfunction

    initial begin
        if (IMG_WIDTH<7 || IMG_HEIGHT<3 || ROW_MINIMUM<1 || ROW_MINIMUM>IMG_WIDTH ||
            COLUMN_MINIMUM<1 || COLUMN_MINIMUM>IMG_HEIGHT || ROI_MARGIN<0 || ROI_MARGIN>65535 ||
            X_BITS<1 || Y_BITS<1 || 64'(IMG_WIDTH)>(64'd1<<X_BITS) ||
            64'(IMG_HEIGHT)>(64'd1<<Y_BITS))
            $fatal(1,"Invalid projection geometry/thresholds/margin");
    end

    always_ff @(posedge clk) begin
        if (reset_n) begin
            if (column_read_enable) column_read<=columns[column_read_address];
            if (column_write_enable) columns[column_write_address]<=column_write_data;
        end
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state<=IDLE; clear_x<=0;scan_x<=0;write_x<=0;column_pending<=0;drain_left<=0;
            row_count<=0;have_rows<=0;have_columns<=0;
            projected_y_min<=0;projected_y_max<=0;projected_x_min<=0;projected_x_max<=0;
            saved_frame_valid<=0;saved_roi_valid<=0;saved_count<=0;
            saved_x_min<=0;saved_x_max<=0;saved_y_min<=0;saved_y_max<=0;
            result_valid<=0;result_frame_valid<=0;roi_valid<=0;raw_fallback<=0;
            roi_x_min<=0;roi_x_max<=0;roi_y_min<=0;roi_y_max<=0;foreground_count<=0;
            qualified_rows<=0;qualified_columns<=0;
        end else begin
            result_valid<=0;roi_valid<=0;
            column_pending<=accept_foreground;
            if (accept_foreground) write_x<=center_x;
            if (frame_start) begin
                state<=CLEAR;clear_x<=0;column_pending<=0;row_count<=0;
                have_rows<=0;have_columns<=0;qualified_rows<=0;qualified_columns<=0;
                raw_fallback<=0;result_frame_valid<=0;
            end else case (state)
                CLEAR: if (clear_x==IMG_WIDTH-1) state<=COLLECT;
                       else clear_x<=clear_x+1'b1;
                COLLECT: begin
                    if (mask_valid) begin
                        row_count<=ROW_BITS'(final_row_count);
                        if (raster_x==IMG_WIDTH-1) begin
                            row_count<=0;
                            if (final_row_count>=ROW_MINIMUM) begin
                                if (!have_rows) projected_y_min<=center_y;
                                projected_y_max<=center_y;have_rows<=1;
                                qualified_rows<=qualified_rows+1'b1;
                            end
                        end
                    end
                    if (raw_result_valid) begin
                        saved_frame_valid<=raw_frame_valid;saved_roi_valid<=raw_roi_valid;
                        saved_count<=raw_count;saved_x_min<=raw_x_min;saved_x_max<=raw_x_max;
                        saved_y_min<=raw_y_min;saved_y_max<=raw_y_max;
                        drain_left<=2;state<=DRAIN;
                    end
                end
                DRAIN: if (drain_left==0) begin scan_x<=0;state<=SCAN_READ; end
                       else drain_left<=drain_left-1'b1;
                SCAN_READ: state<=SCAN_EVAL;
                SCAN_EVAL: begin
                    if (qualified_column) begin
                        if (!have_columns) projected_x_min<=scan_x;
                        projected_x_max<=scan_x;have_columns<=1;
                        qualified_columns<=qualified_columns+1'b1;
                    end
                    if (scan_x==IMG_WIDTH-1) begin
                        result_valid<=1;result_frame_valid<=saved_frame_valid;
                        foreground_count<=saved_count;roi_valid<=saved_roi_valid;
                        raw_fallback<=saved_roi_valid && !supported;
                        if (saved_roi_valid) begin
                            roi_x_min<=pad_x_min(supported ? final_x_min : saved_x_min);
                            roi_x_max<=pad_x_max(supported ? final_x_max : saved_x_max);
                            roi_y_min<=pad_y_min(supported ? projected_y_min : saved_y_min);
                            roi_y_max<=pad_y_max(supported ? projected_y_max : saved_y_max);
                        end else begin roi_x_min<=0;roi_x_max<=0;roi_y_min<=0;roi_y_max<=0;end
                        state<=IDLE;
                    end else begin scan_x<=scan_x+1'b1;state<=SCAN_READ;end
                end
                default: ;
            endcase
        end
    end
endmodule
