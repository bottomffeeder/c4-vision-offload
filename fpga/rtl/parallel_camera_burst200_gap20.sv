

module parallel_camera_burst200_gap20 #(
    parameter integer PHASE_CYCLES=4,
    parameter integer START_GAP_CYCLES=4
) (
    input wire clk_50, link_clk, pll_locked, reset_n,
    input wire [7:0] byte_data,
    input wire byte_valid,
    output wire byte_ready, source_reset_n,
    output wire overflow_seen,
    input wire parallel_req,
    output logic [7:0] parallel_data,
    output logic parallel_ack
);
    wire queue_reset_n=reset_n && pll_locked;
    wire link_reset_n;
    reset_sync source_reset(.clk(clk_50), .async_reset_n(queue_reset_n),
                             .reset_n(source_reset_n));
    reset_sync link_reset(.clk(link_clk), .async_reset_n(queue_reset_n),
                           .reset_n(link_reset_n));
    wire queue_full, queue_empty, queue_valid;
    wire [7:0] queue_data;
    logic fetch_pending, fetch_request, load_bank, tx_bank;
    logic [4:0] load_index, burst_index;
    logic [1:0] bank_ready;

    logic [7:0] burst_storage [0:63];
    wire queue_read=link_reset_n && fetch_request;
    assign byte_ready=source_reset_n && !queue_full;
    async_fifo_gray_fast #(.DATA_WIDTH(8), .ADDR_WIDTH(9), .RD_GRAY_HALF_CYCLE(1)) output_queue (
        .async_reset_n(queue_reset_n),
        .wr_clk(clk_50), .wr_en(byte_valid && byte_ready), .wr_data(byte_data),
        .full(queue_full), .wr_overflow(overflow_seen),
        .rd_clk(link_clk), .rd_en(queue_read), .rd_data(queue_data),
        .rd_valid(queue_valid), .empty(queue_empty));

    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic req_meta, req_sync;
    logic req_qualified, req_candidate_seen;
    typedef enum logic [2:0] {PARK_WAIT_LOW, PARKED, START_GAP,
        FIRST_SETUP, STROBE_HIGH, STROBE_LOW} state_t;
    state_t state;
    localparam integer COUNT_BITS=$clog2((PHASE_CYCLES>START_GAP_CYCLES ?
                                         PHASE_CYCLES : START_GAP_CYCLES)+1);
    logic [COUNT_BITS-1:0] phase_count;
    logic [7:0] next_data;

    wire [5:0] peek_index={tx_bank,(state==STROBE_HIGH || state==STROBE_LOW) ?
                               burst_index+5'd1 : 5'd0};
    logic [5:0] peek_index_registered;
    logic [7:0] peek_group [0:7];
    logic [2:0] peek_select;
    logic [7:0] peek_data;
    always_ff @(posedge link_clk) begin
        peek_index_registered<=peek_index;
        for(integer group=0;group<8;group=group+1)
            peek_group[group]<=burst_storage[{3'(group),peek_index_registered[2:0]}];
        peek_select<=peek_index_registered[5:3];
        peek_data<=peek_group[peek_select];
    end

    initial begin
        if(PHASE_CYCLES!=4 || START_GAP_CYCLES!=4)
            $fatal(1,"Camera candidate retains experimental phase4/gap4 timing at200MHz");
    end

    always_ff @(posedge link_clk or negedge link_reset_n) begin
        if(!link_reset_n) begin
            req_meta<=0; req_sync<=0; req_qualified<=0; req_candidate_seen<=0;
            state<=PARK_WAIT_LOW; parallel_data<=0; parallel_ack<=0;
            phase_count<=0; burst_index<=0; next_data<=0;
            fetch_pending<=0; fetch_request<=0; load_bank<=0; tx_bank<=0; load_index<=0; bank_ready<=0;
        end else begin
            req_meta<=parallel_req; req_sync<=req_meta;
            if(req_sync==req_qualified) req_candidate_seen<=0;
            else if(!req_candidate_seen) req_candidate_seen<=1;
            else begin req_qualified<=req_sync; req_candidate_seen<=0; end

            fetch_request<=0;
            if(!bank_ready[load_bank] && !fetch_pending && !fetch_request && !queue_empty)
                fetch_request<=1;
            if(queue_read) fetch_pending<=1;
            if(queue_valid) begin
                burst_storage[{load_bank,load_index}]<=queue_data;
                fetch_pending<=0;
                if(load_index==31) begin
                    bank_ready[load_bank]<=1;
                    load_bank<=~load_bank; load_index<=0;
                end else load_index<=load_index+1'b1;
            end

            case(state)
                PARK_WAIT_LOW: if(!req_qualified) begin
                    parallel_ack<=1; state<=PARKED;
                end
                PARKED: if(req_qualified && bank_ready[tx_bank]) begin

                    parallel_ack<=0; burst_index<=0;
                    phase_count<=COUNT_BITS'(START_GAP_CYCLES-1); state<=START_GAP;
                end
                START_GAP: if(phase_count==0) begin
                    parallel_data<=peek_data;
                    phase_count<=COUNT_BITS'(PHASE_CYCLES-1); state<=FIRST_SETUP;
                end else phase_count<=phase_count-1'b1;
                FIRST_SETUP: if(phase_count==0) begin
                    parallel_ack<=1; phase_count<=COUNT_BITS'(PHASE_CYCLES-1);
                    state<=STROBE_HIGH;
                end else phase_count<=phase_count-1'b1;
                STROBE_HIGH: if(phase_count==0) begin
                    parallel_ack<=0;
                    if(burst_index==31) begin

                        bank_ready[tx_bank]<=0; tx_bank<=~tx_bank;
                        state<=PARK_WAIT_LOW;
                    end else begin
                        next_data<=peek_data;
                        burst_index<=burst_index+1'b1;
                        phase_count<=COUNT_BITS'(PHASE_CYCLES-1); state<=STROBE_LOW;
                    end
                end else phase_count<=phase_count-1'b1;
                STROBE_LOW: begin

                    if(phase_count==COUNT_BITS'(PHASE_CYCLES-2)) parallel_data<=next_data;
                    if(phase_count==0) begin
                        parallel_ack<=1; phase_count<=COUNT_BITS'(PHASE_CYCLES-1);
                        state<=STROBE_HIGH;
                    end else phase_count<=phase_count-1'b1;
                end
                default: begin parallel_ack<=0; state<=PARK_WAIT_LOW; end
            endcase
        end
    end
endmodule
