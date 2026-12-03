

module c3_roi_lanes #(
    parameter integer IMG_WIDTH=640,IMG_HEIGHT=480
) (
    input wire clk,reset_n,prepare,invalidate,source_error,
    input wire accept,last_pixel,
    input wire [15:0] rgb,
    input wire [7:0] background,
    input wire [9:0] x,
    input wire [8:0] y,
    input wire stream_done,
    input wire signed [8:0] true_shift,
    output wire lanes_ready,
    output logic result_valid,failed,
    output logic [128:0] result_record,
    output logic signed [8:0] result_shift,
    output logic hit,fallback,prev_used_valid,
    output logic [2:0] selected_lane,
    input wire result_taken,
    output wire fallback_start,
    input wire fallback_busy,fallback_done,fallback_passed,fallback_failed,
    input wire fallback_data_valid,
    input wire [15:0] fallback_data,
    input wire [7:0] fallback_background,
    output wire fallback_data_ready,
    output wire fallback_owns_core0
);
    localparam integer K=3;
    localparam integer PIXELS=IMG_WIDTH*IMG_HEIGHT;
    typedef enum logic [2:0] {IDLE,START,CAPTURE,FB_START,FB_RUN,FB_WAIT,READY,FAULT} state_t;
    state_t state;
    logic prev_valid,stream_complete;
    logic signed [8:0] prev_shift,shift_latched;
    logic signed [10:0] candidate[0:K-1];
    logic [K-1:0] candidate_valid,complete;
    wire [K-1:0] ready,done,good;
    wire [128:0] live_record[0:K-1];
    logic [K-1:0] found_latched;
    logic [18:0] fb_index;
    logic [9:0] fb_x;
    logic [8:0] fb_y;
    integer match_count,match_lane;
    always_comb begin
        match_count=0;match_lane=0;
        for(integer i=0;i<K;i=i+1)
            if(candidate_valid[i] && candidate[i]=={{2{shift_latched[8]}},shift_latched}) begin
                match_count=match_count+1;match_lane=i;
            end
    end
    assign lanes_ready=state==CAPTURE && (&ready) && !failed;
    assign fallback_owns_core0=state==FB_START || state==FB_RUN || state==FB_WAIT;
    assign fallback_start=state==FB_START && !fallback_busy && !failed;
    assign fallback_data_ready=state==FB_RUN && ready[0] && !failed;
    wire fb_accept=fallback_data_valid && fallback_data_ready;

    wire signed [8:0] capture_difference = $signed({1'b0,pixel_math_pkg::rgb565_luma(rgb)}) -
        $signed({1'b0,background});
    wire signed [8:0] fallback_difference = $signed({1'b0,pixel_math_pkg::rgb565_luma(fallback_data)}) -
        $signed({1'b0,fallback_background});
    genvar g;
    generate for(g=0;g<K;g=g+1) begin:lane
        wire use_fb=g==0 && fallback_owns_core0;
        wire found,projection_fallback;
        wire [18:0] count;
        wire [15:0] rows,columns;
        wire [9:0] xmin,xmax,raw_xmin,raw_xmax;
        wire [8:0] ymin,ymax,raw_ymin,raw_ymax;
        assign live_record[g]={found,projection_fallback,count,rows,columns,
            raw_xmin,raw_ymin,raw_xmax,raw_ymax,xmin,ymin,xmax,ymax};
        c3_foreground_core #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT),
            .MIN_FOREGROUND_PIXELS(100),.PROJECTION_ROW_MINIMUM(8),
            .PROJECTION_COLUMN_MINIMUM(8),.ROI_MARGIN(16)) core (
            .clk,.reset_n,
            .frame_start(state==START || (g==0 && fallback_start)),
            .pixel_valid(use_fb ? fb_accept : (state==CAPTURE && accept)),
            .frame_end(use_fb ? fb_accept && fb_index==PIXELS-1 : state==CAPTURE && accept && last_pixel),
            .frame_error(source_error),.luma_difference(use_fb ? fallback_difference : capture_difference),
            .brightness_shift(use_fb ? shift_latched : candidate_valid[g] ? candidate[g][8:0] : 9'sd0),
            .x(use_fb ? fb_x : x),.y(use_fb ? fb_y : y),.roi_valid(found),
            .result_valid(done[g]),.result_frame_valid(good[g]),.roi_x_min(xmin),.roi_x_max(xmax),
            .roi_y_min(ymin),.roi_y_max(ymax),.foreground_count(count),.pixel_ready(ready[g]),
            .projection_fallback,.qualified_rows(rows),.qualified_columns(columns),
            .raw_roi_x_min(raw_xmin),.raw_roi_x_max(raw_xmax),.raw_roi_y_min(raw_ymin),.raw_roi_y_max(raw_ymax));
    end endgenerate
    initial if(!(K==3 || K==5)) $fatal(1,"BuildC requires K3 or K5");
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            state<=IDLE;prev_valid<=0;prev_shift<=0;stream_complete<=0;shift_latched<=0;
            candidate_valid<=0;complete<=0;result_valid<=0;result_record<=0;result_shift<=0;
            hit<=0;fallback<=0;prev_used_valid<=0;selected_lane<=0;failed<=0;
            fb_index<=0;fb_x<=0;fb_y<=0;
            found_latched<=0;
            for(integer i=0;i<K;i=i+1) candidate[i]<=0;
        end else if(!failed) begin
            if(invalidate) prev_valid<=0;
            if(source_error || fallback_failed) begin failed<=1;state<=FAULT;prev_valid<=0;result_valid<=0;end
            else if(prepare) begin
                if(state!=IDLE || invalidate) begin failed<=1;state<=FAULT;prev_valid<=0;end
                else begin
                    state<=START;complete<=0;stream_complete<=0;result_valid<=0;
                    hit<=0;fallback<=0;prev_used_valid<=prev_valid;selected_lane<=0;
                    for(integer i=0;i<K;i=i+1) begin
                        candidate[i]<=$signed({{2{prev_shift[8]}},prev_shift})+11'(i-K/2);
                        candidate_valid[i]<=($signed({{2{prev_shift[8]}},prev_shift})+11'(i-K/2)>=-255) &&
                            ($signed({{2{prev_shift[8]}},prev_shift})+11'(i-K/2)<=255);
                    end
                end
            end else case(state)
                IDLE: ;
                START: state<=CAPTURE;
                CAPTURE: begin
                    if(stream_done) begin stream_complete<=1;shift_latched<=true_shift;end
                    for(integer i=0;i<K;i=i+1) if(done[i]) begin
                        if(!good[i]) begin failed<=1;state<=FAULT;prev_valid<=0;end
                        else begin complete[i]<=1;found_latched[i]<=live_record[i][128];end
                    end
                    if(stream_complete && ((complete | ~candidate_valid)=={K{1'b1}})) begin
                        if(match_count>1) begin failed<=1;state<=FAULT;prev_valid<=0;end
                        else begin
                            result_shift<=shift_latched;prev_shift<=shift_latched;prev_valid<=1;
                            if(prev_used_valid && match_count==1) begin
                                result_record<={found_latched[match_lane],live_record[match_lane][127:0]};selected_lane<=3'(match_lane);
                                hit<=1;result_valid<=1;state<=READY;
                            end else begin
                                fallback<=1;selected_lane<=0;fb_index<=0;fb_x<=0;fb_y<=0;state<=FB_START;
                            end
                        end
                    end
                end
                FB_START: if(fallback_start) state<=FB_RUN;
                FB_RUN: begin
                    if(fb_accept) begin
                        fb_index<=fb_index+1'b1;
                        if(fb_x==IMG_WIDTH-1) begin fb_x<=0;fb_y<=fb_y+1'b1;end
                        else fb_x<=fb_x+1'b1;
                    end
                    if(fallback_done) begin
                        if(!fallback_passed || fb_index!=PIXELS) begin failed<=1;state<=FAULT;prev_valid<=0;end
                        else state<=FB_WAIT;
                    end
                end
                FB_WAIT: if(done[0]) begin
                    if(!good[0]) begin failed<=1;state<=FAULT;prev_valid<=0;end
                    else begin result_record<=live_record[0];result_valid<=1;state<=READY;end
                end
                READY: if(result_taken) begin result_valid<=0;state<=IDLE;end
                default: begin failed<=1;state<=FAULT;prev_valid<=0;end
            endcase
        end
    end
endmodule
