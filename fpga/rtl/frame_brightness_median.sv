

module frame_brightness_median #(
    parameter integer FRAME_PIXELS = 307200,
    parameter integer COUNT_BITS = 19
) (
    input logic clk, reset_n, start,
    input logic sample_valid,
    output wire sample_ready,
    input logic [15:0] current_rgb565,
    input logic [7:0] background_luma,
    output wire busy,
    output logic done, valid, failed,
    output logic signed [8:0] brightness_shift,
    output logic [COUNT_BITS-1:0] samples_seen
);
    import pixel_math_pkg::rgb565_luma;
    typedef enum logic [2:0] {IDLE, CLEAR, COLLECT, BIN_WRITE, SCAN_READ, SCAN_EVAL, FAULT} state_t;
    state_t state;
    (* ramstyle = "M9K" *) logic [COUNT_BITS-1:0] histogram [0:510];
    logic [COUNT_BITS-1:0] histogram_read;
    logic [8:0] clear_bin, sample_bin, scan_bin, lower_bin;
    logic lower_found;
    logic [COUNT_BITS:0] cumulative;
    wire signed [9:0] sample_delta = $signed({2'b00,rgb565_luma(current_rgb565)}) -
                                    $signed({2'b00,background_luma});
    wire [8:0] incoming_bin = 9'(sample_delta + 10'sd255);
    wire accept_sample = sample_valid && sample_ready;
    wire histogram_read_enable = accept_sample || state == SCAN_READ;
    wire [8:0] histogram_read_address = accept_sample ? incoming_bin : scan_bin;
    wire histogram_write_enable = state == CLEAR || (state == BIN_WRITE && !(&histogram_read));
    wire [8:0] histogram_write_address = state == CLEAR ? clear_bin : sample_bin;
    wire [COUNT_BITS-1:0] histogram_write_data = state == CLEAR ? '0 : histogram_read + 1'b1;
    wire [COUNT_BITS:0] cumulative_next = cumulative + {1'b0,histogram_read};
    wire [8:0] median_lower_bin = lower_found ? lower_bin : scan_bin;
    wire signed [10:0] median_sum = $signed({2'b00,median_lower_bin}) +
                                   $signed({2'b00,scan_bin}) - 11'sd510;
    assign sample_ready = state == COLLECT;
    assign busy = state != IDLE;

    initial begin
        if (COUNT_BITS < 1 || COUNT_BITS > 31 || FRAME_PIXELS < 1 ||
            64'(FRAME_PIXELS) > ((64'd1 << COUNT_BITS)-1))
            $fatal(1,"Invalid brightness histogram frame/count parameters");
    end

    always_ff @(posedge clk) begin
        if (histogram_read_enable) histogram_read <= histogram[histogram_read_address];
        if (histogram_write_enable) histogram[histogram_write_address] <= histogram_write_data;
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state<=IDLE; clear_bin<=0; sample_bin<=0; scan_bin<=0; lower_bin<=0;
            lower_found<=0; cumulative<=0; samples_seen<=0;
            brightness_shift<=0; done<=0; valid<=0; failed<=0;
        end else begin
            done<=0;
            case (state)
                IDLE: if (start) begin
                    clear_bin<=0; samples_seen<=0; cumulative<=0; lower_found<=0;
                    scan_bin<=0; lower_bin<=0; brightness_shift<=0; valid<=0; failed<=0;
                    state<=CLEAR;
                end
                CLEAR: if (clear_bin==510) state<=COLLECT;
                       else clear_bin<=clear_bin+1'b1;
                COLLECT: if (accept_sample) begin sample_bin<=incoming_bin; state<=BIN_WRITE; end
                BIN_WRITE: if (&histogram_read) begin failed<=1; done<=1; state<=FAULT; end
                           else begin
                               samples_seen<=samples_seen+1'b1;
                               if (samples_seen==FRAME_PIXELS-1) state<=SCAN_READ;
                               else state<=COLLECT;
                           end
                SCAN_READ: state<=SCAN_EVAL;
                SCAN_EVAL: begin
                    cumulative<=cumulative_next;
                    if (!lower_found && cumulative_next>(FRAME_PIXELS-1)/2) begin
                        lower_bin<=scan_bin; lower_found<=1;
                    end
                    if (cumulative_next>FRAME_PIXELS/2) begin

                        brightness_shift<=9'(median_sum / 11'sd2);
                        valid<=1; done<=1; state<=IDLE;
                    end else if (scan_bin==510) begin failed<=1; done<=1; state<=FAULT; end
                    else begin scan_bin<=scan_bin+1'b1; state<=SCAN_READ; end
                end
                default: state<=FAULT;
            endcase
        end
    end
endmodule
