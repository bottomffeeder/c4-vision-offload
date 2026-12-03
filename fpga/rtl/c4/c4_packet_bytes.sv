

module c4_packet_bytes #(
    parameter integer IMG_WIDTH=640, IMG_HEIGHT=480
) (
    input wire clk,reset_n,
    input wire [1:0] frame_mode,
    output logic [7:0] byte_data,
    output wire byte_valid,
    input wire byte_ready,frame_ready,source_error,
    input wire [447:0] fault_body,
    input wire [31:0] frame_id,
    input wire [479:0] roi_body,
    input wire [31:0] frame_age_cycles,
    input wire offered_slot,
    input wire [23:0] offered_base_word,
    output logic selected_read_slot,
    output logic [23:0] selected_base_word,
    output logic packet_start,packet_done,
    output logic [1:0] packet_kind,
    input wire timing_valid,
    input wire [31:0] capture_cycles,frame_period_cycles,
    output logic read_start,
    output wire [23:0] read_offset,
    output logic [24:0] read_count,
    output wire [8:0] read_rows,
    input wire read_busy,read_done,read_passed,read_failed,data_valid,
    input wire [15:0] data,
    output wire data_ready,
    output logic read_error
);
    localparam integer WORDS=IMG_WIDTH*IMG_HEIGHT;
    localparam logic [1:0] MODE_VERIFY=0,MODE_SKIP=1,MODE_INVALID=2,MODE_FULL=3;
    localparam logic [1:0] K_PFR4=0,K_FULL=1,K_CROP=2,K_EMPTY=3;
    typedef enum logic [4:0] {IDLE,DECIDE,SETUP,SETUP2,HEADER_CRC,HEADER_READY,HEADER_ACK,
        PAYLOAD_READY,PAYLOAD_ACK,PAD_READY,PAD_ACK,ROI_CRC,ROI_READY,ROI_ACK,
        END_WAIT,TRAILER_READY,TRAILER_ACK,FAULT,FAULT_WAIT,FAULT_CRC,FAULT_READY,FAULT_ACK} state_t;
    state_t state;
    logic [1:0] mode_latched;
    logic second_pass,low_byte,pending_last,payload_phase;
    logic [31:0] selected_id,selected_period,selected_capture,latency_cycles;
    logic [23:0] slot_base,row_base;
    logic [9:0] crop_w;
    logic [8:0] crop_h,rows_left;
    logic [18:0] expected_words,accepted_words;
    logic [19:0] payload_index;
    wire [19:0] payload_bytes={expected_words,1'b0};
    wire [4:0] pad_bytes=5'(-payload_bytes);
    wire [19:0] packet_bytes=payload_bytes+20'(pad_bytes)+20'd128;
    logic [4:0] pad_index;
    logic read_inflight,read_complete;
    logic [6:0] index;
    logic [31:0] record_crc,payload_crc;
    logic [3:0] fault_settle;

    logic [15:0] fifo[0:15];
    logic [3:0] wr_ptr,rd_ptr;
    logic [4:0] fill_count;
    wire [7:0] flags=roi_body[439:432];
    wire [15:0] bx0=flags[4] ? roi_body[239:224] : roi_body[175:160];
    wire [15:0] by0=flags[4] ? roi_body[223:208] : roi_body[159:144];
    wire [15:0] bx1=flags[4] ? roi_body[207:192] : roi_body[143:128];
    wire [15:0] by1=flags[4] ? roi_body[191:176] : roi_body[127:112];
    wire box_ok=bx0<=bx1 && bx1<IMG_WIDTH && by0<=by1 && by1<IMG_HEIGHT;
    wire active=state!=IDLE && state!=FAULT && !read_error;
    assign byte_valid=state==HEADER_ACK || state==PAYLOAD_ACK || state==PAD_ACK ||
        state==ROI_ACK || state==TRAILER_ACK || state==FAULT_ACK;
    assign data_ready=active && payload_phase && fill_count<16 && accepted_words<expected_words;
    assign read_offset=0;
    assign read_rows=rows_left;
    wire fill=data_valid && data_ready;
    wire emit_payload=state==PAYLOAD_READY && byte_ready && fill_count!=0;
    wire pop=emit_payload && low_byte;
    wire [7:0] payload_byte=low_byte ? fifo[rd_ptr][7:0] : fifo[rd_ptr][15:8];
    function automatic [31:0] crc_byte(input [31:0] prior,input [7:0] value);
        reg [31:0] c;
        begin
            c=prior^{24'd0,value};
            for(integer b=0;b<8;b=b+1)c=(c>>1)^(c[0] ? 32'hedb88320:32'd0);
            return c;
        end
    endfunction
    wire [7:0] record_crc_byte=state==HEADER_CRC ? header_byte(index[4:0]) :
        state==ROI_CRC ? roi_byte(index[5:0]) : state==FAULT_CRC ? fault_byte(index) : byte_data;
    wire [31:0] record_crc_next=crc_byte(record_crc,record_crc_byte);
    function automatic [7:0] word_byte(input [31:0] value,input [1:0] n);
        return value[31-8*n -:8];
    endfunction
    function automatic [7:0] header_byte(input [4:0] n);
        if(n<4)return word_byte(packet_kind==K_PFR4 ? 32'h50465234:32'h50465235,n[1:0]);
        case(n)
            4:return packet_kind==K_PFR4 ? 4:5;
            5:return 1;
            6:return packet_kind==K_PFR4 ? 15:{6'd0,packet_kind};
            7:return 32;
            8:return {6'd0,crop_w[9:8]};
            9:return crop_w[7:0];
            10:return {7'd0,crop_h[8]};
            11:return crop_h[7:0];
            default:begin
                if(n<16)return word_byte(32'(payload_bytes),n[1:0]);
                if(n<20)return word_byte(selected_id,n[1:0]);
                if(n<24)return word_byte(selected_capture,n[1:0]);
                if(n<28)return word_byte(32'(packet_bytes),n[1:0]);
                return word_byte(~record_crc,n[1:0]);
            end
        endcase
    endfunction
    function automatic [7:0] roi_byte(input [5:0] n);
        if(n<60)return roi_body[479-8*n -:8];
        return word_byte(~record_crc,n[1:0]);
    endfunction
    function automatic [7:0] trailer_byte(input [4:0] n);
        if(n<4)return word_byte(32'h454e4431,n[1:0]);
        if(n<8)return word_byte(selected_id,n[1:0]);
        if(n<12)return word_byte(32'(expected_words),n[1:0]);
        if(n<16)return word_byte(~payload_crc,n[1:0]);
        if(n<20)return word_byte(latency_cycles,n[1:0]);
        if(n<24)return word_byte(selected_period,n[1:0]);
        if(n<28)return word_byte(32'(packet_bytes),n[1:0]);
        return word_byte(~record_crc,n[1:0]);
    endfunction
    function automatic [7:0] fault_byte(input [6:0] n);
        if(n<4)return word_byte(32'h50464431,n[1:0]);
        case(n)
            4:return 3;
            5,6:return 0;
            7:return 128;
            default:begin
                if(n<64)return fault_body[447-8*(n-8) -:8];
                if(n<124)return 0;
                return word_byte(~record_crc,n[1:0]);
            end
        endcase
    endfunction
    initial if(IMG_WIDTH<1 || IMG_WIDTH>640 || IMG_HEIGHT<1 || IMG_HEIGHT>480 ||
        (WORDS*2+128)%32!=0)$fatal(1,"Unsupported C3 packet geometry");
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n)begin
            state<=IDLE;mode_latched<=MODE_FULL;second_pass<=0;
            selected_id<=0;selected_period<=0;selected_capture<=0;latency_cycles<=0;slot_base<=0;
            crop_w<=0;crop_h<=0;expected_words<=0;accepted_words<=0;payload_index<=0;
            pad_index<=0;payload_phase<=0;rows_left<=0;row_base<=0;read_inflight<=0;read_complete<=0;
            read_count<=0;byte_data<=0;read_start<=0;read_error<=0;
            selected_read_slot<=0;selected_base_word<=0;packet_start<=0;packet_done<=0;packet_kind<=K_PFR4;
            index<=0;record_crc<=32'hffffffff;payload_crc<=32'hffffffff;
            low_byte<=0;pending_last<=0;wr_ptr<=0;rd_ptr<=0;fill_count<=0;fault_settle<=0;
        end else begin
            read_start<=0;packet_start<=0;packet_done<=0;
            if(fill)begin fifo[wr_ptr]<=data;wr_ptr<=wr_ptr+1'b1;accepted_words<=accepted_words+1'b1;end
            if(pop)rd_ptr<=rd_ptr+1'b1;
            case({fill,pop})
                2'b10:fill_count<=fill_count+1'b1;
                2'b01:fill_count<=fill_count-1'b1;
                default:;
            endcase
            if(active && payload_phase)begin
                if(read_inflight)begin
                    if(read_done && read_passed)begin

                        read_inflight<=0;rows_left<=0;read_complete<=1;
                    end
                end else if(rows_left!=0 && !read_busy && !read_start)begin
                    read_start<=1;read_inflight<=1;selected_base_word<=row_base;
                end
            end
            if(active && (read_failed || source_error))begin read_error<=1;state<=FAULT;end
            else case(state)
                IDLE:if(source_error || (frame_ready && frame_mode==MODE_INVALID))begin read_error<=1;state<=FAULT;end
                else if(byte_ready && frame_ready && !read_busy && timing_valid)begin
                    selected_id<=frame_id;packet_start<=1;second_pass<=0;mode_latched<=frame_mode;
                    selected_read_slot<=offered_slot;slot_base<=offered_base_word;selected_base_word<=offered_base_word;
                    selected_period<=frame_period_cycles;selected_capture<=capture_cycles;state<=DECIDE;
                end
                DECIDE:state<=SETUP;
                SETUP:begin
                    if(mode_latched==MODE_FULL || second_pass)packet_kind<=K_PFR4;
                    else if(selected_id<=4 || !flags[3])packet_kind<=mode_latched==MODE_SKIP ? K_EMPTY:K_FULL;
                    else packet_kind<=K_CROP;
                    if(mode_latched==MODE_INVALID ||
                        (mode_latched!=MODE_FULL && !second_pass && selected_id>4 && flags[3] && !box_ok))begin
                        read_error<=1;state<=FAULT;
                    end else state<=SETUP2;
                end
                SETUP2:begin
                    index<=0;record_crc<=32'hffffffff;payload_crc<=32'hffffffff;
                    accepted_words<=0;payload_index<=0;pad_index<=0;wr_ptr<=0;rd_ptr<=0;fill_count<=0;low_byte<=0;
                    read_inflight<=0;payload_phase<=1;
                    case(packet_kind)
                        K_CROP:begin
                            crop_w<=10'(bx1-bx0+1'b1);crop_h<=9'(by1-by0+1'b1);
                            expected_words<=19'(bx1-bx0+1'b1)*19'(by1-by0+1'b1);
                            row_base<=slot_base+24'(by0)*24'(IMG_WIDTH)+24'(bx0);
                            rows_left<=9'(by1-by0+1'b1);read_count<=25'(bx1-bx0+1'b1);read_complete<=0;
                        end
                        K_EMPTY:begin
                            crop_w<=0;crop_h<=0;expected_words<=0;row_base<=slot_base;rows_left<=0;read_count<=0;read_complete<=1;
                        end
                        default:begin
                            crop_w<=10'(IMG_WIDTH);crop_h<=9'(IMG_HEIGHT);expected_words<=19'(WORDS);
                            row_base<=slot_base;rows_left<=1;read_count<=25'(WORDS);read_complete<=0;
                        end
                    endcase
                    state<=HEADER_CRC;
                end
                HEADER_CRC:begin
                    record_crc<=record_crc_next;
                    if(index==27)begin index<=0;state<=HEADER_READY;end else index<=index+1'b1;
                end
                HEADER_READY:if(byte_ready)begin byte_data<=header_byte(index[4:0]);state<=HEADER_ACK;end
                HEADER_ACK:if(byte_ready)begin
                    if(index==31)begin index<=0;record_crc<=32'hffffffff;state<=payload_bytes==0 ? ROI_CRC:PAYLOAD_READY;end
                    else begin index<=index+1'b1;state<=HEADER_READY;end
                end
                PAYLOAD_READY:if(emit_payload)begin
                    byte_data<=payload_byte;payload_crc<=crc_byte(payload_crc,payload_byte);
                    pending_last<=payload_index==payload_bytes-1'b1;payload_index<=payload_index+1'b1;low_byte<=~low_byte;state<=PAYLOAD_ACK;
                end
                PAYLOAD_ACK:if(byte_ready)begin
                    if(!pending_last)state<=PAYLOAD_READY;else if(pad_bytes!=0)state<=PAD_READY;
                    else begin index<=0;state<=ROI_CRC;end
                end
                PAD_READY:if(byte_ready)begin byte_data<=0;state<=PAD_ACK;end
                PAD_ACK:if(byte_ready)begin
                    if(pad_index==pad_bytes-1'b1)begin index<=0;state<=ROI_CRC;end
                    else begin pad_index<=pad_index+1'b1;state<=PAD_READY;end
                end
                ROI_CRC:begin
                    record_crc<=record_crc_next;
                    if(index==59)begin index<=0;state<=ROI_READY;end else index<=index+1'b1;
                end
                ROI_READY:if(byte_ready)begin byte_data<=roi_byte(index[5:0]);state<=ROI_ACK;end
                ROI_ACK:if(byte_ready)begin
                    if(index==63)begin index<=0;record_crc<=32'hffffffff;state<=END_WAIT;end
                    else begin index<=index+1'b1;state<=ROI_READY;end
                end
                END_WAIT:if(read_complete && !read_inflight && accepted_words==expected_words && fill_count==0)begin
                    payload_phase<=0;index<=0;state<=TRAILER_READY;
                end
                TRAILER_READY:if(byte_ready)begin byte_data<=trailer_byte(index[4:0]);state<=TRAILER_ACK;end
                TRAILER_ACK:if(byte_ready)begin

                    if(index==0)latency_cycles<=frame_age_cycles;
                    if(index<28)record_crc<=record_crc_next;
                    if(index==31)begin
                        if(mode_latched==MODE_VERIFY && !second_pass)begin second_pass<=1;state<=SETUP;end
                        else begin state<=IDLE;packet_done<=1;end
                    end else begin index<=index+1'b1;state<=TRAILER_READY;end
                end
                FAULT:begin payload_phase<=0;fault_settle<=15;state<=FAULT_WAIT;end
                FAULT_WAIT:if(fault_settle!=0)fault_settle<=fault_settle-1'b1;
                else begin index<=0;record_crc<=32'hffffffff;state<=FAULT_CRC;end
                FAULT_CRC:begin
                    record_crc<=record_crc_next;
                    if(index==123)begin index<=0;state<=FAULT_READY;end else index<=index+1'b1;
                end
                FAULT_READY:if(byte_ready)begin byte_data<=fault_byte(index);state<=FAULT_ACK;end
                FAULT_ACK:if(byte_ready)begin index<=index+1'b1;state<=FAULT_READY;end
                default:begin read_error<=1;state<=FAULT;end
            endcase
        end
    end
endmodule
