

module c4_sdram_pins (
    input  wire        clk, reset_n,
    output wire        sdram_clk,
    output wire        sdram_cs_n,
    output wire        sdram_cke,
    output logic       sdram_ras_n /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    output logic       sdram_cas_n /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    output logic       sdram_we_n /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    output logic [12:0] sdram_addr /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    output logic [1:0] sdram_ba /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    output logic [1:0] sdram_dqm /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */,
    inout  wire [15:0] sdram_dq,
    input  wire        command_valid,
    input  wire        exclusive,
    input  wire [2:0]  command,
    input  wire [23:0] word_address,
    input  wire [63:0] write_words,
    input  wire [7:0]  write_enables,
    input  wire [2:0]  read_owner,
    input  wire [3:0]  read_lanes,
    output logic       command_ready,
    output logic       reply_valid,
    output logic [2:0] reply_owner,
    output logic [15:0] reply_data,
    output logic       initialized,
    output logic [6:0] phase,
    output logic       refresh_epoch,
    output wire        write_fenced,
    output wire [3:0]  open_banks,
    output wire [51:0] open_rows
);
    localparam logic [2:0] NOP=3'b111, ACT=3'b011, PRE=3'b010,
                           REF=3'b001, MRS=3'b000, RD=3'b101, WR=3'b100;

    localparam integer READ_CAPTURE_OFFSET = 3;

    logic [3:0] open;
    logic [12:0] row[0:3];
    logic [1:0] rcd[0:3], rp[0:3], rc[0:3], rrd;
    logic [2:0] ras[0:3], protect_row[0:3], recovery;
    logic [1:0] wr_left;
    logic [2:0] write_recovery;
    logic [47:0] wr_tail;
    logic [5:0] wr_enable_tail;
    logic [5:0] rd_slots, useful_slots;
    logic [2:0] owner_slots[0:5];
    logic dq_out_en /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_ENABLE_REGISTER=ON" */;
    logic sample_arm_valid, sample_valid, captured_valid, read_releasing;
    logic [2:0] sample_arm_owner, sample_owner, captured_owner;
    logic [15:0] dq_out /* synthesis ALTERA_ATTRIBUTE = "FAST_OUTPUT_REGISTER=ON" */;
    logic [15:0] dq_sample /* synthesis ALTERA_ATTRIBUTE = "FAST_INPUT_REGISTER=ON" */;

    (* preserve, dont_merge *) logic [2:0] cmd_prepare;
    (* preserve, dont_merge *) logic [12:0] addr_prepare;
    (* preserve, dont_merge *) logic [1:0] bank_prepare, dqm_prepare;
    (* preserve, dont_merge *) logic [15:0] data_prepare;
    (* preserve, dont_merge *) logic oe_prepare;
    logic [13:0] startup;
    logic [1:0] epoch;
    wire [1:0] raw_bank=word_address[20:19];
    wire [1:0] bank=word_address[9] && (raw_bank==0 || raw_bank==3) ? ~raw_bank : raw_bank;
    wire [12:0] mapped_row={word_address[23:21],word_address[18:9]};
    wire [8:0] col=word_address[8:0];
    wire row_hit=open[bank] && row[bank]==mapped_row;
    wire refresh_pre=refresh_epoch && phase==118;
    wire refresh_cmd=refresh_epoch && phase==120;
    wire fire=command_ready && command_valid;
    wire init_pre=startup==12500;
    wire init_ref=startup>=12502 && startup<=12530 && startup[1:0]==2;
    wire init_mrs=startup==12534;

    assign sdram_clk=~clk;
    assign sdram_cs_n=1'b0;
    assign sdram_cke=1'b1;
    assign sdram_dq=dq_out_en ? dq_out : 16'hzzzz;
    assign write_fenced=write_recovery==0;
    assign open_banks=open;
    assign open_rows={row[3],row[2],row[1],row[0]};

    always_ff @(posedge clk) dq_sample<=sdram_dq;

    always_comb begin
        command_ready=0;
        if(initialized && recovery==0 && !refresh_pre && !refresh_cmd &&
           !(refresh_epoch && phase==119)) begin
            case(command)
                ACT: command_ready=!open[bank] && rp[bank]==0 && rc[bank]==0 &&
                    rrd==0 && !(refresh_epoch && phase>=116 && phase<124);
                PRE: command_ready=open[bank] && ras[bank]==0 && protect_row[bank]==0;
                RD: command_ready=row_hit && rcd[bank]==0 && col[1:0]==0 &&
                    rd_slots[5:3]==0 && wr_left==0 && !oe_prepare &&
                    phase<=109;
                WR: command_ready=row_hit && rcd[bank]==0 && col[1:0]==0 &&
                    rd_slots[3:0]==0 && !read_releasing && wr_left==0 &&
                    (exclusive ? phase<=112 : phase<=40);
                default: command_ready=0;
            endcase
        end
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            {sdram_ras_n,sdram_cas_n,sdram_we_n}<=NOP;
            sdram_addr<=0;sdram_ba<=0;sdram_dqm<=3;
            dq_out<=0;dq_out_en<=0;
        end else begin
            {sdram_ras_n,sdram_cas_n,sdram_we_n}<=cmd_prepare;
            sdram_addr<=addr_prepare;sdram_ba<=bank_prepare;sdram_dqm<=dqm_prepare;
            dq_out<=data_prepare;dq_out_en<=oe_prepare;
        end
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            startup<=0;initialized<=0;phase<=0;epoch<=0;refresh_epoch<=0;
            open<=0;rrd<=0;recovery<=0;wr_left<=0;write_recovery<=0;wr_tail<=0;wr_enable_tail<=0;
            rd_slots<=0;useful_slots<=0;sample_valid<=0;sample_owner<=0;read_releasing<=0;
            sample_arm_valid<=0;sample_arm_owner<=0;
            captured_valid<=0;captured_owner<=0;
            reply_valid<=0;reply_owner<=0;reply_data<=0;
            oe_prepare<=0;data_prepare<=0;dqm_prepare<=3;
            {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=NOP;
            addr_prepare<=0;bank_prepare<=0;
            for(int n=0;n<4;n++) begin row[n]<=0;rcd[n]<=0;rp[n]<=0;rc[n]<=0;ras[n]<=0;protect_row[n]<=0;end
            for(int n=0;n<6;n++) owner_slots[n]<=0;
        end else begin
            {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=NOP;
            dqm_prepare<=rd_slots[2] ? 2'b00 : 2'b11;
            oe_prepare<=0;

            read_releasing<=rd_slots[0];
            sample_arm_valid<=useful_slots[4-READ_CAPTURE_OFFSET];
            sample_arm_owner<=owner_slots[4-READ_CAPTURE_OFFSET];
            sample_valid<=sample_arm_valid;
            sample_owner<=sample_arm_owner;
            captured_valid<=sample_valid;
            captured_owner<=sample_owner;
            reply_valid<=captured_valid;
            reply_owner<=captured_owner;
            if(captured_valid) reply_data<=dq_sample;
            rd_slots<={1'b0,rd_slots[5:1]};
            useful_slots<={1'b0,useful_slots[5:1]};
            for(int n=0;n<5;n++) owner_slots[n]<=owner_slots[n+1];
            if(rrd!=0) rrd<=rrd-1'b1;
            if(recovery!=0) recovery<=recovery-1'b1;
            if(write_recovery!=0) write_recovery<=write_recovery-1'b1;
            for(int n=0;n<4;n++) begin
                if(rcd[n]!=0) rcd[n]<=rcd[n]-1'b1;
                if(rp[n]!=0) rp[n]<=rp[n]-1'b1;
                if(rc[n]!=0) rc[n]<=rc[n]-1'b1;
                if(ras[n]!=0) ras[n]<=ras[n]-1'b1;
                if(protect_row[n]!=0) protect_row[n]<=protect_row[n]-1'b1;
            end

            if(!initialized) begin
                startup<=startup+1'b1;
                if(init_pre) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=PRE;
                    addr_prepare<=13'h400;
                end else if(init_ref) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=REF;
                    addr_prepare<=0;
                end else if(init_mrs) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=MRS;
                    addr_prepare<=13'h032;
                end else if(startup==12537) initialized<=1;
            end else begin
                phase<=phase+1'b1;
                if(phase==127) begin
                    epoch<=epoch==2 ? 2'd0 : epoch+1'b1;
                    refresh_epoch<=epoch==1;
                end
                if(wr_left!=0) begin
                    oe_prepare<=1;
                    data_prepare<=wr_tail[15:0];
                    dqm_prepare<=~wr_enable_tail[1:0];
                    wr_left<=wr_left-1'b1;
                    wr_tail<=wr_tail>>16;
                    wr_enable_tail<=wr_enable_tail>>2;
                end
                if(refresh_pre) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=PRE;
                    addr_prepare<=13'h400;
                    open<=0;
                    for(int n=0;n<4;n++) rp[n]<=1;
                end else if(refresh_cmd) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=REF;
                    recovery<=3;
                end else if(fire) begin
                    {cmd_prepare[2],cmd_prepare[1],cmd_prepare[0]}<=command;
                    bank_prepare<=bank;
                    case(command)
                        ACT: begin
                            open[bank]<=1;row[bank]<=mapped_row;addr_prepare<=mapped_row;
                            rcd[bank]<=1;rc[bank]<=2;ras[bank]<=2;rrd<=1;
                        end
                        PRE: begin
                            open[bank]<=0;addr_prepare<=0;rp[bank]<=1;
                        end
                        RD: begin
                            addr_prepare<={4'b0,col};

                            dqm_prepare<=0;
                            rd_slots[5:2]<=4'hf;
                            useful_slots[5:2]<=read_lanes;
                            for(int n=2;n<6;n++) owner_slots[n]<=read_owner;
                            protect_row[bank]<=7;
                        end
                        WR: begin
                            addr_prepare<={4'b0,col};
                            oe_prepare<=1;data_prepare<=write_words[15:0];
                            dqm_prepare<=~write_enables[1:0];
                            wr_left<=3;wr_tail<=write_words[63:16];wr_enable_tail<=write_enables[7:2];
                            protect_row[bank]<=4;

                            write_recovery<=6;
                        end
                        default: begin end
                    endcase
                end
            end
        end
    end
endmodule
