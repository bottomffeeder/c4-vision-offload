

module c3_slot_controller (
    input wire clk,reset_n,enabled,camera_settled,source_error,
    input wire [1:0] mode_async,
    input wire writer_done,writer_valid,timing_valid,
    input wire [31:0] capture_cycles,period_cycles,
    input wire [10:0] fifo_highwater,
    input wire packet_start,packet_done,selected_read_slot,
    input wire cal_busy,cal_done,cal_passed,cal_failed,
    input wire [31:0] background_crc,
    input wire arm_ready,roi_valid,median_valid,median_done,
    input wire [128:0] roi_record,
    input wire signed [8:0] roi_shift,
    input wire roi_edge_changed,
    input wire roi_hit,roi_fallback,roi_prev_valid,fallback_owns_core0,
    input wire [2:0] roi_lane,
    output logic prepare,capture_request,roi_taken,predictor_invalidate,
    output logic write_slot,
    output wire scan_slot,
    output logic capture_processing,
    output wire calibrated,cal_start,calibrate,
    output wire [1:0] calibration_index,
    output wire frame_ready,offered_slot,
    output wire [1:0] offered_mode,
    output wire [31:0] offered_id,offered_capture_cycles,offered_period_cycles,
    output wire [31:0] frame_age_cycles,
    output wire [479:0] roi_body,
    output logic failed,started,
    output wire [31:0] debug_state
);
    localparam integer K=3;
    localparam logic [2:0] FREE=0,WRITING=1,ANALYZING=2,READY=3,READING=4;
    typedef enum logic [2:0] {J_IDLE,J_PREP,J_CAPTURE,J_COMMIT,J_CAL_START,J_CAL_RUN,J_ANALYZE,J_FAULT} job_t;
    job_t job;
    logic [2:0] slot_state[0:1];
    logic [1:0] mode[0:1];
    logic [31:0] id[0:1],duration[0:1],period[0:1];
    localparam logic [1:0] B_NONE=0,B_CAL=1,B_BYPASS=2,B_ROI=3;
    logic [1:0] body_kind[0:1];
    logic [2:0] body_members[0:1];
    logic [1:0] body_lane[0:1];

    logic [28:0] body_tail[0:1],body_median[0:1];

    logic [115:0] body_record[0:1];
    logic signed [8:0] body_shift[0:1];
    logic [3:0] body_flags[0:1];
    logic [6:0] body_fifo[0:1];
    logic [31:0] next_id,reference_crc;
    logic [28:0] cycles,median_cycles;
    logic [2:0] members;
    logic working_slot,reading,reading_slot,cal_serial_wait,bypass,median_seen;
    logic [10:0] highwater;

    logic [31:0] age_clock;
    logic [31:0] commit_stamp[0:1];
    logic [1:0] commit_valid,age_expired;
    wire body_slot=reading ? reading_slot:offered_slot;
    wire [31:0] elapsed_cycles=age_clock-commit_stamp[body_slot];
    assign frame_age_cycles=!commit_valid[body_slot] ? 32'd0 :
        age_expired[body_slot] ? 32'hffffffff:elapsed_cycles;

    always_ff @(posedge clk)
        if(reset_n && writer_done && writer_valid && job==J_CAPTURE)
            commit_stamp[working_slot]<=age_clock;
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n)begin age_clock<=0;commit_valid<=0;age_expired<=0;end
        else begin
            age_clock<=age_clock+1'b1;
            for(integer s=0;s<2;s=s+1)
                if(commit_valid[s] && age_clock-commit_stamp[s]==32'hffffffff)age_expired[s]<=1;
            if(packet_done)commit_valid[reading_slot]<=0;
            if(writer_done && writer_valid && job==J_CAPTURE)begin
                commit_valid[working_slot]<=1;age_expired[working_slot]<=0;
            end
        end
    end
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic [1:0] mode_meta,mode_sync;
    wire free_available=slot_state[0]==FREE || slot_state[1]==FREE;
    wire free_slot=slot_state[0]!=FREE;
    assign calibrated=members==4;
    assign scan_slot=working_slot;
    assign calibrate=job==J_CAL_START || job==J_CAL_RUN;
    assign cal_start=job==J_CAL_START && !cal_busy && !failed;
    assign calibration_index=members[1:0];
    assign frame_ready=!failed && !reading && (slot_state[0]==READY || slot_state[1]==READY);
    assign offered_slot=slot_state[0]!=READY || (slot_state[1]==READY && id[1]<id[0]);
    assign offered_mode=mode[offered_slot];
    assign offered_id=id[offered_slot];assign offered_capture_cycles=duration[offered_slot];
    assign offered_period_cycles=period[offered_slot];
    wire [1:0] debug0=slot_state[0]==FREE ? 0 : slot_state[0]==WRITING ? 1 : slot_state[0]==READING ? 3 : 2;
    wire [1:0] debug1=slot_state[1]==FREE ? 0 : slot_state[1]==WRITING ? 1 : slot_state[1]==READING ? 3 : 2;
    assign debug_state={4'(job),8'd0,1'b0,write_slot,job==J_CAPTURE,job==J_COMMIT,
        reading,reading_slot,debug1,debug0,next_id[9:0]};
    function automatic [479:0] make_body(
        input [31:0] fid,crc,tail,median_tail,
        input [2:0] member_count,
        input bit uncomputed,edge_changed,
        input [115:0] record_value,
        input signed [8:0] shift_value,
        input bit hit_value,fallback_value,prev_value,
        input [1:0] lane_value,
        input [6:0] fifo_value
    );
        logic found,projection;
        logic [18:0] count;
        logic [8:0] rows;
        logic [9:0] cols;
        logic [9:0] rx0,rx1,x0,x1;
        logic [8:0] ry0,ry1,y0,y1;
        logic [7:0] flags;
        logic [15:0] diagnostics;
        begin
            {found,projection,count,rows,cols,rx0,ry0,rx1,ry1,x0,y0,x1,y1}=record_value;
            flags=fid<=4 ? (fid==4 ? 8'd3 : 8'd1) : uncomputed ? 8'h42 :
                (8'h26 | (found ? 8'h08 : 0) | (projection ? 8'h10 : 0) | (edge_changed ? 8'h80:0));
            diagnostics=fid<=4 ? 16'd0 : {hit_value,fallback_value,prev_value,1'b0,lane_value,3'(K),fifo_value};
            make_body={32'h524f4932,8'd2,flags,8'd32,8'd16,fid,crc,16'(member_count),8'd8,8'd8,
                32'(count),{{7{shift_value[8]}},shift_value},16'(rows),16'(cols),
                16'(rx0),16'(ry0),16'(rx1),16'(ry1),16'(x0),16'(y0),16'(x1),16'(y1),
                tail,median_tail,32'd5,diagnostics};
        end
    endfunction
    function automatic [115:0] narrow_record(input [128:0] r);

        return {r[128:108],r[100:92],r[85:76],r[75:0]};
    endfunction
    function automatic [6:0] fifo_bucket(input [10:0] value);
        return value>=1016 ? 7'd127:7'(value>>3);
    endfunction

    wire [1:0] o_kind=body_kind[body_slot];
    wire [2:0] o_members=body_members[body_slot];
    wire [3:0] o_flags=body_flags[body_slot];
    assign roi_body=o_kind==B_NONE ? 480'd0 : make_body(id[body_slot],
        o_kind==B_CAL && o_members!=4 ? 32'd0 : reference_crc,
        body_tail[body_slot],body_median[body_slot],o_kind==B_CAL ? o_members : 3'd4,
        o_kind==B_BYPASS,o_flags[3],body_record[body_slot],body_shift[body_slot],
        o_flags[2],o_flags[1],o_flags[0],body_lane[body_slot],body_fifo[body_slot]);
    initial if(!(K==3 || K==5)) $fatal(1,"Invalid C3 lane count");

    wire job_error=source_error || cal_failed || (enabled && mode_sync==2'b10) ||
        cycles==29'd499999999 || (writer_done && job!=J_CAPTURE);
    always_ff @(posedge clk) begin
        if(reset_n && !failed && enabled && !job_error) case(job)
            J_COMMIT: if(timing_valid && capture_cycles!=0 && period_cycles!=0 && calibrated && bypass) begin
                body_members[working_slot]<=4;
                body_tail[working_slot]<=0;
                body_median[working_slot]<=0;
                body_record[working_slot]<=0;
                body_shift[working_slot]<=0;
                body_flags[working_slot]<=0;
                body_lane[working_slot]<=0;
                body_fifo[working_slot]<=fifo_bucket(highwater);
            end
            J_CAL_RUN: if(cal_done && cal_passed) begin
                body_members[working_slot]<=members+1'b1;
                body_tail[working_slot]<=cycles+1'b1;
                body_median[working_slot]<=0;
                body_record[working_slot]<=0;
                body_shift[working_slot]<=0;
                body_flags[working_slot]<=0;
                body_lane[working_slot]<=0;
                body_fifo[working_slot]<=0;
            end
            J_ANALYZE: if(roi_valid) begin
                body_members[working_slot]<=4;
                body_tail[working_slot]<=cycles+1'b1;
                body_median[working_slot]<=median_cycles;
                body_record[working_slot]<=narrow_record(roi_record);
                body_shift[working_slot]<=roi_shift;
                body_flags[working_slot]<={roi_edge_changed,roi_hit,roi_fallback,roi_prev_valid};
                body_lane[working_slot]<=roi_lane[1:0];
                body_fifo[working_slot]<=fifo_bucket(highwater);
            end
            default:;
        endcase
    end
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            job<=J_IDLE;slot_state[0]<=FREE;slot_state[1]<=FREE;
            mode[0]<=3;mode[1]<=3;mode_meta<=3;mode_sync<=3;
            id[0]<=0;id[1]<=0;duration[0]<=0;duration[1]<=0;period[0]<=0;period[1]<=0;
            for(integer i=0;i<2;i=i+1) body_kind[i]<=B_NONE;
            next_id<=1;reference_crc<=0;cycles<=0;median_cycles<=0;members<=0;highwater<=0;
            working_slot<=0;write_slot<=0;reading<=0;reading_slot<=0;cal_serial_wait<=0;bypass<=0;median_seen<=0;
            capture_processing<=0;prepare<=0;capture_request<=0;roi_taken<=0;predictor_invalidate<=1;failed<=0;started<=0;
        end else begin
            mode_meta<=mode_async;mode_sync<=mode_meta;
            prepare<=0;capture_request<=0;roi_taken<=0;predictor_invalidate<=!calibrated;
            if(!failed) begin
                if(job_error) begin
                    failed<=1;job<=J_FAULT;predictor_invalidate<=1;
                end else if(enabled) begin
                    if(job==J_COMMIT || job==J_CAL_START || job==J_CAL_RUN || job==J_ANALYZE) cycles<=cycles+1'b1;
                    if((job==J_COMMIT || job==J_ANALYZE) && median_done && !median_seen) begin
                        median_cycles<=cycles+1'b1;median_seen<=1;
                    end
                    if(packet_start) begin
                        if(reading || slot_state[selected_read_slot]!=READY) begin
                            failed<=1;job<=J_FAULT;predictor_invalidate<=1;
                        end else begin reading<=1;reading_slot<=selected_read_slot;slot_state[selected_read_slot]<=READING;end
                    end
                    if(packet_done) begin
                        if(!reading || slot_state[reading_slot]!=READING) begin failed<=1;job<=J_FAULT;predictor_invalidate<=1;end
                        else begin
                            slot_state[reading_slot]<=FREE;reading<=0;
                            if(id[reading_slot]<=4) cal_serial_wait<=0;
                        end
                    end
                    case(job)
                        J_IDLE: if(camera_settled && free_available && !cal_serial_wait && !fallback_owns_core0 && !cal_busy) begin
                            working_slot<=calibrated ? free_slot : 1'b0;write_slot<=calibrated ? free_slot : 1'b0;
                            slot_state[calibrated ? free_slot : 1'b0]<=WRITING;
                            mode[calibrated ? free_slot : 1'b0]<=mode_sync;
                            bypass<=calibrated && mode_sync==3;
                            capture_processing<=calibrated && mode_sync!=3;
                            if(!calibrated) begin cal_serial_wait<=1;capture_request<=1;job<=J_CAPTURE;end
                            else if(mode_sync==3) begin predictor_invalidate<=1;capture_request<=1;job<=J_CAPTURE;end
                            else begin prepare<=1;job<=J_PREP;end
                        end
                        J_PREP: if(arm_ready) begin capture_request<=1;job<=J_CAPTURE;end
                        J_CAPTURE: if(writer_done) begin
                            if(!writer_valid || next_id==0 || slot_state[working_slot]!=WRITING) begin failed<=1;job<=J_FAULT;predictor_invalidate<=1;end
                            else begin
                                id[working_slot]<=next_id;next_id<=next_id+1'b1;slot_state[working_slot]<=ANALYZING;
                                highwater<=fifo_highwater;cycles<=0;median_cycles<=0;median_seen<=median_valid;job<=J_COMMIT;
                            end
                        end
                        J_COMMIT: if(!timing_valid || !capture_cycles || !period_cycles) begin failed<=1;job<=J_FAULT;predictor_invalidate<=1;end
                            else begin
                                duration[working_slot]<=capture_cycles;period[working_slot]<=period_cycles;
                                if(!calibrated) job<=J_CAL_START;
                                else if(bypass) begin
                                    body_kind[working_slot]<=B_BYPASS;

                                    slot_state[working_slot]<=READY;job<=J_IDLE;cycles<=0;
                                end else job<=J_ANALYZE;
                            end
                        J_CAL_START: if(cal_start) job<=J_CAL_RUN;
                        J_CAL_RUN: if(cal_done) begin
                            if(!cal_passed) begin failed<=1;job<=J_FAULT;predictor_invalidate<=1;end
                            else begin
                                body_kind[working_slot]<=B_CAL;

                                members<=members+1'b1;if(members==3) reference_crc<=background_crc;
                                slot_state[working_slot]<=READY;job<=J_IDLE;cycles<=0;started<=1;
                            end
                        end
                        J_ANALYZE: if(roi_valid) begin
                            body_kind[working_slot]<=B_ROI;

                            slot_state[working_slot]<=READY;roi_taken<=1;job<=J_IDLE;cycles<=0;
                        end
                        default: begin failed<=1;job<=J_FAULT;predictor_invalidate<=1;end
                    endcase
                end
            end
        end
    end
endmodule
