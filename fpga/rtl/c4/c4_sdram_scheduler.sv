

module c4_sdram_scheduler (
    input  wire         clk, reset_n, hard_fault, c_exclusive, b_active,
    input  wire         pixel_accept, writer_ending,
    output wire         pixel_permit, writer_fenced,
    input  wire [95:0]  reader_address,
    input  wire [3:0]   reader_read,
    output wire [3:0]   reader_waitrequest, reader_readdatavalid,
    output wire [15:0]  reader_readdata,
    input  wire         c_write,
    input  wire [15:0]  c_writedata,
    input  wire [23:0]  writer_address,
    input  wire         writer_write,
    input  wire [15:0]  writer_writedata,
    input  wire [1:0]   writer_byteenable,
    output wire         writer_waitrequest,
    output logic        failed,
    output wire         initialized,
    output wire [7:0]   writer_queued,
    output wire         sdram_clk,sdram_cs_n,sdram_cke,
    output wire         sdram_ras_n,sdram_cas_n,sdram_we_n,
    output wire [12:0]  sdram_addr,
    output wire [1:0]   sdram_ba,sdram_dqm,
    inout  wire [15:0]  sdram_dq
);
    localparam logic [2:0] WR=3'b100,RD=3'b101,NOP=3'b111;
    localparam integer B=0,L=1,F=2,C=3,W=4,B_NEXT=5,C_WRITE=6;
    wire [6:0] phase;
    wire refresh_epoch, pin_write_fenced;
    wire [3:0] open_banks;
    wire [51:0] open_rows;
    logic [5:0] admit_count, write_budget;
    logic fair_fallback;
    wire live=initialized && !failed && !hard_fault;
    wire [3:0] group_valid, group_wait;
    wire [23:0] target[0:6];
    wire [3:0] group_lanes[0:3];
    wire [2:0] op[0:6];
    wire [6:0] hit;
    wire [71:0] staged_words;
    wire [3:0] staged;
    wire queue_failed;
    wire [2:0] write_count=write_budget>=4 ? 3'd4 : 3'(write_budget);
    wire write_window=phase<=40;
    wire read_window=phase>=45 && phase<=109 && phase[1:0]==1;
    wire b_window=read_window && phase<85;
    wire l_window=read_window && (phase>=85 || !b_active);

    wire w_need=write_budget!=0 && writer_queued!=0 &&
        (write_count==4 || (writer_ending && !writer_write && writer_queued==8'(write_count)));
    wire w_ready=w_need && 4'(write_count)<=staged;
    wire b_lookahead=group_valid[B] && target[B][8:0]>=9'd472;
    wire [23:0] c_address=reader_address[24*C+:24];
    wire c_write_ready=c_write && c_exclusive;
    logic command_valid;
    logic [2:0] owner;
    wire command_ready, reply_valid;
    wire [2:0] reply_owner;
    wire accepted=command_valid && command_ready;
    wire put=writer_write && !writer_waitrequest;
    wire take=accepted && owner==W && op[W]==WR;

    assign target[B_NEXT]={target[B][23:9]+15'd1,9'd0};
    assign target[C_WRITE]={c_address[23:2],2'b00};
    assign pixel_permit=live && !c_exclusive && phase<112 && admit_count<36;
    assign writer_waitrequest=!live || c_exclusive || writer_queued==128;
    assign writer_fenced=writer_queued==0 && pin_write_fenced;
    genvar r;
    generate
    for(r=0;r<4;r=r+1) begin: readers
        localparam integer CLIENT=r;
        wire allowed=live && (CLIENT==C ? c_exclusive && !c_write : !c_exclusive);
        wire take_group=accepted && owner==CLIENT && op[CLIENT]==RD;
        c4_read_groups collect(
            .clk,.reset_n,.read(reader_read[CLIENT] && allowed),
            .address(reader_address[24*CLIENT+:24]),.waitrequest(group_wait[CLIENT]),
            .group_valid(group_valid[CLIENT]),.group_address(target[CLIENT]),
            .group_lanes(group_lanes[CLIENT]),.group_take(take_group)
        );
        assign reader_waitrequest[CLIENT]=CLIENT==C && c_write ?
            !(accepted && owner==C_WRITE && op[C_WRITE]==WR) :
            !allowed || group_wait[CLIENT];
        assign reader_readdatavalid[CLIENT]=reply_valid && reply_owner==CLIENT && !failed;
    end
    endgenerate

    c4_write_queue write_queue(
        .clk,.reset_n,.put,.address(writer_address),.word_data({writer_byteenable,writer_writedata}),
        .take,.take_count(write_count),.head_address(target[W]),.head_words(staged_words),
        .staged,.queued(writer_queued),.failed(queue_failed)
    );
    genvar p;
    generate
    for(p=0;p<7;p=p+1) begin: plan
        localparam integer TARGET=p;
        localparam logic IS_WRITE=TARGET==W || TARGET==C_WRITE;
        localparam integer BANK_SET=(TARGET==B || TARGET==B_NEXT) ? 1 :
                                    (TARGET==W || TARGET==L) ? 2 : 0;
        c4_sdram_row_plan #(.BANK_SET(BANK_SET)) row_plan(
            .address(target[TARGET]),.open_banks,.open_rows,.write(IS_WRITE),
            .command(op[TARGET]),.row_hit(hit[TARGET])
        );
    end
    endgenerate

    always_comb begin
        command_valid=live;
        owner=0;
        if(c_exclusive) begin

            if(c_write_ready) owner=3'(C_WRITE);
            else if(group_valid[C]) owner=3'(C);
            else command_valid=0;
        end else if(write_window && w_need && (!hit[W] || w_ready))
            owner=3'(W);
        else if(b_window && group_valid[B] && hit[B])
            owner=3'(B);
        else if(l_window && group_valid[F] && hit[F] &&
                (fair_fallback || !group_valid[L] || !hit[L]))
            owner=3'(F);
        else if(l_window && group_valid[L] && hit[L])
            owner=3'(L);
        else if(phase>=116 && writer_queued!=0 && !hit[W])
            owner=3'(W);
        else if(group_valid[B] && !hit[B])
            owner=3'(B);
        else if(b_lookahead && !hit[B_NEXT])
            owner=3'(B_NEXT);
        else if(group_valid[L] && !hit[L] &&
                (!group_valid[F] || hit[F] || !fair_fallback))
            owner=3'(L);
        else if(group_valid[F] && !hit[F])
            owner=3'(F);
        else command_valid=0;
    end

    logic [63:0] wr_data;
    logic [7:0] wr_mask;
    always_comb begin
        wr_data=0;wr_mask=0;
        if(owner==C_WRITE) begin
            wr_data[c_address[1:0]*16+:16]=c_writedata;
            wr_mask[c_address[1:0]*2+:2]=2'b11;
        end else for(integer i=0;i<4;i++) begin
            wr_data[i*16+:16]=staged_words[i*18+:16];
            if(i<write_count) wr_mask[i*2+:2]=staged_words[i*18+16+:2];
        end
    end

    c4_sdram_pins pins(
        .clk,.reset_n,.sdram_clk,.sdram_cs_n,.sdram_cke,.sdram_ras_n,.sdram_cas_n,
        .sdram_we_n,.sdram_addr,.sdram_ba,.sdram_dqm,.sdram_dq,
        .command_valid,.exclusive(c_exclusive),.command(op[owner]),.word_address(target[owner]),
        .write_words(wr_data),.write_enables(wr_mask),.read_owner(owner),
        .read_lanes(group_lanes[owner[1:0]]),.command_ready,.reply_valid,
        .reply_owner,.reply_data(reader_readdata),.initialized,.phase,.refresh_epoch,
        .write_fenced(pin_write_fenced),.open_banks,.open_rows
    );

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin admit_count<=0;write_budget<=0;fair_fallback<=0;failed<=0;end
        else begin
            if(hard_fault || queue_failed) failed<=1;
            if(phase==127) begin
                admit_count<=0;
                write_budget<=writer_queued>=36 ? 6'd36 : 6'(writer_queued);
            end else begin
                if(pixel_accept) admit_count<=admit_count+1'b1;
                if(take) write_budget<=write_budget-6'(write_count);
            end
            if(accepted && op[owner]==RD && (owner==L || owner==F))
                fair_fallback<=owner==L;
        end
    end
endmodule
