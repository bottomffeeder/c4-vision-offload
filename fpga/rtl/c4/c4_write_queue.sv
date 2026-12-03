

module c4_write_queue (
    input  wire        clk, reset_n,
    input  wire        put,
    input  wire [23:0] address,
    input  wire [17:0] word_data,
    input  wire        take,
    input  wire [2:0]  take_count,
    output wire [23:0] head_address,
    output wire [71:0] head_words,
    output logic [3:0] staged,
    output logic [7:0] queued,
    output logic       failed
);
    (* ramstyle="M9K" *) logic [17:0] ram[0:127];
    logic [17:0] ram_out;
    logic [17:0] head[0:7];
    logic [6:0] wr_ptr, fetch_ptr;
    logic [2:0] stage_wr, stage_rd;
    logic [7:0] unfetched;
    logic [23:0] first_addr, tail_addr;
    logic fetch_pending;
    wire [3:0] drained=take ? 4'(take_count) : 4'd0;

    wire fetch=unfetched!=0 && staged+4'(fetch_pending)<8;
    wire [7:0] queue_next=queued+8'(put)-8'(drained);

    assign head_address=first_addr;
    genvar i;
    generate
    for(i=0;i<4;i=i+1) begin: head_word
        assign head_words[i*18+:18]=head[stage_rd+3'(i)];
    end
    endgenerate

    always_ff @(posedge clk) begin
        if(put) ram[wr_ptr]<=word_data;
        if(fetch) ram_out<=ram[fetch_ptr];
        if(fetch_pending) head[stage_wr]<=ram_out;
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            staged<=0;queued<=0;unfetched<=0;fetch_pending<=0;
            wr_ptr<=0;fetch_ptr<=0;stage_wr<=0;stage_rd<=0;
            first_addr<=0;tail_addr<=0;failed<=0;
        end else begin
            fetch_pending<=fetch;
            queued<=queue_next;
            unfetched<=unfetched+8'(put)-8'(fetch);
            staged<=staged+4'(fetch_pending)-drained;
            if(fetch) fetch_ptr<=fetch_ptr+1'b1;
            if(fetch_pending) stage_wr<=stage_wr+1'b1;
            if(take) begin
                stage_rd<=stage_rd+take_count;
                first_addr<=first_addr+24'(take_count);
            end
            if(put) begin
                if(queued==8'(drained)) first_addr<=address;
                else if(address!=tail_addr) failed<=1;
                tail_addr<=address+1'b1;
                wr_ptr<=wr_ptr+1'b1;
            end
            if((put && queued==128 && !take) || (take && (take_count==0 || drained>staged)))
                failed<=1;
        end
    end
endmodule
