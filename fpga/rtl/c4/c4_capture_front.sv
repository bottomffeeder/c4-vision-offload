

module c4_capture_front #(
    parameter integer IMG_WIDTH=640, IMG_HEIGHT=480,
    parameter integer FIFO_GUARD=960,
    parameter integer URGENT_AFTER=1536,
    parameter bit DEADLINE_AWARE=0,
    parameter integer WATCHDOG_CYCLES=50000000,
    parameter logic [23:0] BACKGROUND_BASE=24'h000000
) (
    input wire clk,reset_n,prepare,
    input wire [31:0] epoch,
    input wire capture_sof,capture_eof,capture_abort,accept,pixel_offered,
    input wire [15:0] rgb,
    input wire writer_commit,writer_valid,lanes_ready,
    input wire [10:0] fifo_level,
    output wire arm_ready,pixel_ready,last_pixel,
    output wire [7:0] background,
    output logic [9:0] x,
    output logic [8:0] y,
    output logic lane_start,stream_done,failed,
    output logic [3:0] fault_code,
    output logic [10:0] fifo_highwater,
    output logic [18:0] sample_count,
    output logic signed [8:0] true_shift,
    output logic median_valid,
    output wire median_done,
    output wire [23:0] bg_address,
    output wire bg_read,
    input wire bg_waitrequest,bg_readdatavalid,
    input wire [15:0] bg_readdata,
    output wire bg_busy,bg_urgent,
    output logic [12:0] max_line_cycles
);
    localparam integer PIXELS=IMG_WIDTH*IMG_HEIGHT;
    localparam logic [1:0] PF_IDLE=0,PF_START=1,PF_RUN=2;
    logic [1:0] pf_state;
    logic prepared,active,sof_seen,eof_seen,commit_seen,done_sent;
    logic [31:0] frame_epoch;
    logic [1:0] bank_valid;
    logic [8:0] bank_row[0:1];
    logic [31:0] bank_epoch[0:1];
    (* ramstyle="M9K" *) logic [7:0] bank0[0:IMG_WIDTH-1];
    (* ramstyle="M9K" *) logic [7:0] bank1[0:IMG_WIDTH-1];
    logic [7:0] bg0_showahead,bg1_showahead;
    logic load_bank;
    logic [8:0] load_row;
    logic [10:0] load_index;
    logic [12:0] line_age;

    wire [13:0] deadline_work=14'(IMG_WIDTH-load_index)*14'd4+14'd256;
    assign bg_urgent=pf_state!=PF_IDLE && (DEADLINE_AWARE ?
        (load_row==0 || {1'b0,line_age}+deadline_work>=14'd3072) : line_age>=URGENT_AFTER);
    wire rd_start=pf_state==PF_START && !bg_busy && !failed;
    wire rd_valid,rd_done,rd_passed,rd_failed;
    wire [15:0] rd_data;
    wire rd_ready=pf_state==PF_RUN && !failed;
    wire [23:0] row_address=BACKGROUND_BASE+24'(load_row)*24'(IMG_WIDTH);
    c4_background_row_reader #(.ROW_WORDS(IMG_WIDTH),.MAX_PENDING(16),.WATCHDOG_CYCLES(WATCHDOG_CYCLES)) reader (
        .clk,.reset_n,.start(rd_start),.abort(failed),.base_word(row_address),
        .busy(bg_busy),.done(rd_done),.passed(rd_passed),.failed(rd_failed),
        .failure_code(),.failure_address(),.data_valid(rd_valid),.data_ready(rd_ready),
        .data(rd_data),.av_address(bg_address),.av_read(bg_read),
        .av_waitrequest(bg_waitrequest),.av_readdatavalid(bg_readdatavalid),.av_readdata(bg_readdata));
    wire med_ready,med_done,med_good,med_failed;
    assign median_done=med_done && med_good;
    wire signed [8:0] med_shift;
    frame_brightness_median #(.FRAME_PIXELS(PIXELS)) median (
        .clk,.reset_n,.start(prepare && !failed),.sample_valid(accept && !failed),
        .sample_ready(med_ready),.current_rgb565(rgb),.background_luma(background),
        .busy(),.done(med_done),.valid(med_good),.failed(med_failed),
        .brightness_shift(med_shift),.samples_seen());
    wire bank=y[0];
    wire tag_ok=bank_valid[bank] && bank_row[bank]==y && bank_epoch[bank]==frame_epoch;
    assign background=bank ? bg1_showahead : bg0_showahead;
    assign arm_ready=prepared && !sof_seen && bank_valid[0] && bank_row[0]==0 &&
                     bank_epoch[0]==frame_epoch && med_ready && lanes_ready && !failed;
    assign pixel_ready=active && sample_count<PIXELS && tag_ok && med_ready && lanes_ready && !failed;
    assign last_pixel=sample_count==PIXELS-1;

    wire advance_row=accept && x==IMG_WIDTH-1 && !last_pixel;
    wire [9:0] next_x=accept ? (x==IMG_WIDTH-1 ? 10'd0 : x+1'b1) : x;
    always_ff @(posedge clk) begin
        bg0_showahead<=bank0[next_x];
        bg1_showahead<=bank1[next_x];
        if(rd_valid && rd_ready && load_index<IMG_WIDTH) begin
            if(load_bank) bank1[load_index]<=rd_data[7:0];
            else bank0[load_index]<=rd_data[7:0];
        end
    end
    initial begin
        if(IMG_WIDTH<3 || IMG_WIDTH>640 || IMG_HEIGHT<3 || IMG_HEIGHT>480 || PIXELS>307200 ||
           FIFO_GUARD<1 || FIFO_GUARD>1024) $fatal(1,"Invalid capture front parameters");
    end
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            pf_state<=PF_IDLE;prepared<=0;active<=0;sof_seen<=0;eof_seen<=0;
            commit_seen<=0;done_sent<=0;frame_epoch<=0;bank_valid<=0;
            bank_row[0]<=0;bank_row[1]<=0;bank_epoch[0]<=0;bank_epoch[1]<=0;
            load_bank<=0;load_row<=0;load_index<=0;line_age<=0;max_line_cycles<=0;x<=0;y<=0;sample_count<=0;
            true_shift<=0;median_valid<=0;lane_start<=0;stream_done<=0;
            failed<=0;fault_code<=0;fifo_highwater<=0;
        end else begin
            lane_start<=0;stream_done<=0;
            if(!failed) begin
                if(pf_state!=PF_IDLE && line_age!=8191) line_age<=line_age+1'b1;
                if(prepared && !done_sent && fifo_level>fifo_highwater) fifo_highwater<=fifo_level;
                if(prepared && !done_sent && fifo_level>=FIFO_GUARD) begin failed<=1;fault_code<=4;end
                else if(capture_abort && prepared) begin failed<=1;fault_code<=5;end
                else if(sof_seen && !eof_seen && sample_count==PIXELS && pixel_offered)
                    begin failed<=1;fault_code<=3;end
                else if(rd_failed || med_failed) begin failed<=1;fault_code<=6;end
                else if(prepare) begin
                    if(active || bg_busy || (prepared && !done_sent)) begin failed<=1;fault_code<=3;end
                    else begin
                        prepared<=1;active<=0;sof_seen<=0;eof_seen<=0;commit_seen<=0;done_sent<=0;
                        frame_epoch<=epoch;bank_valid<=0;x<=0;y<=0;sample_count<=0;
                        median_valid<=0;true_shift<=0;fifo_highwater<=fifo_level;lane_start<=1;max_line_cycles<=0;
                        load_bank<=0;load_row<=0;load_index<=0;line_age<=0;pf_state<=PF_START;
                    end
                end else begin
                    if(pf_state==PF_START && rd_start) pf_state<=PF_RUN;
                    if(rd_valid && rd_ready) begin
                        if(rd_data[15:8]!=0 || load_index>=IMG_WIDTH) begin failed<=1;fault_code<=2;end
                        else load_index<=load_index+1'b1;
                    end
                    if(pf_state==PF_RUN && rd_done) begin
                        if(load_row!=0 && line_age>max_line_cycles) max_line_cycles<=line_age;
                        if(!rd_passed || load_index!=IMG_WIDTH) begin failed<=1;fault_code<=6;end
                        else begin bank_valid[load_bank]<=1;bank_row[load_bank]<=load_row;
                            bank_epoch[load_bank]<=frame_epoch;pf_state<=PF_IDLE;end
                    end
                    if(capture_sof) begin
                        if(!arm_ready) begin failed<=1;fault_code<=3;end
                        else begin active<=1;sof_seen<=1;end
                    end
                    if(active && bank_valid[bank] && !tag_ok) begin failed<=1;fault_code<=1;end
                    if(accept) begin
                        if(!pixel_ready) begin failed<=1;fault_code<=3;end
                        else begin
                            sample_count<=sample_count+1'b1;
                            if(last_pixel) active<=0;
                            else if(x==IMG_WIDTH-1) begin x<=0;y<=y+1'b1;end
                            else x<=x+1'b1;
                            if(x==0 && y<IMG_HEIGHT-1) begin
                                if(pf_state!=PF_IDLE) begin failed<=1;fault_code<=1;end
                                else begin load_bank<=!bank;load_row<=y+1'b1;load_index<=0;line_age<=0;
                                    bank_valid[!bank]<=0;pf_state<=PF_START;end
                            end
                        end
                    end
                    if(capture_eof) begin
                        if(!sof_seen || eof_seen || !(sample_count==PIXELS || (accept && last_pixel)))
                            begin failed<=1;fault_code<=3;end
                        else eof_seen<=1;
                    end
                    if(writer_commit) begin
                        if(!writer_valid || !sof_seen) begin failed<=1;fault_code<=5;end
                        else commit_seen<=1;
                    end
                    if(med_done) begin
                        if(!med_good || sample_count!=PIXELS) begin failed<=1;fault_code<=3;end
                        else begin true_shift<=med_shift;median_valid<=1;end
                    end
                    if(commit_seen && eof_seen && median_valid && !done_sent) begin
                        done_sent<=1;stream_done<=1;
                    end
                end
            end
        end
    end
endmodule
