

module sdram_frontend_block_compare_pending #(
    parameter integer ADDR_BITS=24,
    parameter integer WATCHDOG_CYCLES=50000000,
    parameter integer BLOCK_BITS=6,
    parameter integer MAX_PENDING=8
) (
    input wire clk,reset_n,start,
    input wire [ADDR_BITS-1:0] base_word,background_base_word,
    input wire [ADDR_BITS:0] word_count,
    output wire busy,
    output logic done,passed,failed,
    output logic [1:0] failure_code,
    output logic [ADDR_BITS-1:0] failure_address,
    output logic [15:0] failure_expected,failure_actual,
    output wire data_valid,
    input wire data_ready,
    output wire [15:0] data,
    output wire [7:0] background_luma,
    output wire [ADDR_BITS-1:0] data_address,av_address,
    output wire av_read,
    input wire av_waitrequest,av_readdatavalid,
    input wire [15:0] av_readdata
);
    localparam integer DEPTH=1<<BLOCK_BITS;
    localparam integer WB=WATCHDOG_CYCLES<2 ? 1 : $clog2(WATCHDOG_CYCLES);
    localparam integer PB=MAX_PENDING<2 ? 1 : $clog2(MAX_PENDING+1);
    typedef enum logic [2:0] {IDLE,LOAD_COLOR,LOAD_BG,DRAIN,FAULT} state_t;
    state_t state;
    logic [ADDR_BITS-1:0] base_latched,bg_latched,command_address;
    logic [ADDR_BITS:0] count_latched,block_start;

    logic [BLOCK_BITS:0] block_count,issued_count,replied_count;
    logic [PB-1:0] pending_count;
    logic [BLOCK_BITS-1:0] drain_index;
    logic command_active;
    logic [WB-1:0] watchdog;
    (* ramstyle="M9K" *) logic [15:0] colors[0:DEPTH-1];
    (* ramstyle="M9K" *) logic [7:0] backgrounds[0:DEPTH-1];
    logic [15:0] color_showahead;
    logic [7:0] background_showahead,first_background;
    logic first_background_forward;
    wire loading=state==LOAD_COLOR || state==LOAD_BG;
    wire bg_phase=state==LOAD_BG;
    assign busy=state!=IDLE;
    assign av_read=command_active;
    assign av_address=command_address;
    assign data_address=base_latched+block_start[ADDR_BITS-1:0]+ADDR_BITS'(drain_index);
    assign data_valid=state==DRAIN && !failed;
    assign data=color_showahead;
    assign background_luma=first_background_forward ? first_background : background_showahead;
    wire read_fire=command_active && !av_waitrequest;

    wire reply_fire=av_readdatavalid && loading && (pending_count!=0 || read_fire);
    wire pop=data_valid && data_ready;

    wire [BLOCK_BITS-1:0] memory_read_index=state==DRAIN ?
        drain_index+BLOCK_BITS'(pop) : {BLOCK_BITS{1'b0}};

    always_ff @(posedge clk) begin
        color_showahead<=colors[memory_read_index];
        background_showahead<=backgrounds[memory_read_index];
        first_background_forward<=reply_fire && bg_phase && replied_count==0;
        first_background<=av_readdata[7:0];
    end
    wire progress=read_fire || reply_fire;
    wire unexpected_reply=av_readdatavalid && !reply_fire;
    wire invalid_background=reply_fire && bg_phase && av_readdata[15:8]!=0;
    wire [BLOCK_BITS:0] issued_after=issued_count+(BLOCK_BITS+1)'(read_fire);
    wire [BLOCK_BITS:0] replied_after=replied_count+(BLOCK_BITS+1)'(reply_fire);
    wire [PB:0] pending_after={1'b0,pending_count}+(PB+1)'(read_fire)-(PB+1)'(reply_fire);
    wire [ADDR_BITS-1:0] segment_base=(bg_phase ? bg_latched : base_latched)+block_start[ADDR_BITS-1:0];
    wire [ADDR_BITS:0] next_block=block_start+{{(ADDR_BITS-BLOCK_BITS){1'b0}},block_count};
    wire [ADDR_BITS:0] remaining=count_latched-next_block;

    initial begin
        if(ADDR_BITS<8 || ADDR_BITS>32 || BLOCK_BITS<2 || BLOCK_BITS>8 ||
           BLOCK_BITS>ADDR_BITS || WATCHDOG_CYCLES<1 || MAX_PENDING<1 || MAX_PENDING>DEPTH)
            $fatal(1,"Invalid pending block comparison parameters");
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            state<=IDLE;base_latched<=0;bg_latched<=0;count_latched<=0;
            block_start<=0;block_count<=0;issued_count<=0;replied_count<=0;
            pending_count<=0;drain_index<=0;command_active<=0;command_address<=0;watchdog<=0;
            done<=0;passed<=0;failed<=0;failure_code<=0;
            failure_address<=0;failure_expected<=0;failure_actual<=0;
        end else begin
            done<=0;
            if(!loading || progress) watchdog<=0;
            else if(!failed) watchdog<=watchdog+1'b1;
            if(failed && state!=IDLE) begin

                if(!command_active || read_fire) begin command_active<=0;state<=FAULT;end
            end else if(state!=IDLE && (unexpected_reply || invalid_background ||
                    (loading && !progress && watchdog==WATCHDOG_CYCLES-1))) begin
                failed<=1;passed<=0;done<=1;
                failure_code<=unexpected_reply || invalid_background ? 2'd2 : 2'd3;

                failure_address<=segment_base+ADDR_BITS'(replied_count);
                failure_expected<=0;failure_actual<=av_readdata;
                if(!command_active || read_fire) begin command_active<=0;state<=FAULT;end
            end else case(state)
                IDLE: if(start) begin
                    passed<=0;failed<=0;failure_code<=0;failure_address<=0;
                    failure_expected<=0;failure_actual<=0;
                    base_latched<=base_word;bg_latched<=background_base_word;
                    count_latched<=word_count;block_start<=0;issued_count<=0;replied_count<=0;
                    pending_count<=0;drain_index<=0;
                    block_count<=word_count>DEPTH ? (BLOCK_BITS+1)'(DEPTH) : (BLOCK_BITS+1)'(word_count);
                    if(word_count==0 || 64'(base_word)+64'(word_count)>(64'd1<<ADDR_BITS) ||
                            64'(background_base_word)+64'(word_count)>(64'd1<<ADDR_BITS) ||
                            !(64'(base_word)+64'(word_count)<=64'(background_base_word) ||
                              64'(background_base_word)+64'(word_count)<=64'(base_word))) begin
                        failed<=1;done<=1;failure_code<=1;
                    end else begin state<=LOAD_COLOR;command_active<=1;command_address<=base_word;end
                end
                LOAD_COLOR,LOAD_BG: begin
                    issued_count<=issued_after;replied_count<=replied_after;
                    pending_count<=PB'(pending_after);
                    if(reply_fire) begin
                        if(bg_phase) backgrounds[replied_count[BLOCK_BITS-1:0]]<=av_readdata[7:0];
                        else colors[replied_count[BLOCK_BITS-1:0]]<=av_readdata;
                    end

                    if(!command_active || read_fire) begin
                        command_active<=issued_after<block_count && pending_after<MAX_PENDING;
                        command_address<=segment_base+ADDR_BITS'(issued_after);
                    end

                    if(replied_after==block_count) begin
                        command_active<=0;issued_count<=0;replied_count<=0;pending_count<=0;
                        if(bg_phase) begin drain_index<=0;state<=DRAIN;end
                        else begin state<=LOAD_BG;command_active<=1;
                            command_address<=bg_latched+block_start[ADDR_BITS-1:0];end
                    end
                end
                DRAIN: if(pop) begin
                    if({1'b0,drain_index}+1'b1==block_count) begin
                        if(next_block==count_latched) begin passed<=1;done<=1;state<=IDLE;end
                        else begin
                            block_start<=next_block;
                            block_count<=remaining>DEPTH ? (BLOCK_BITS+1)'(DEPTH) : (BLOCK_BITS+1)'(remaining);
                            issued_count<=0;replied_count<=0;pending_count<=0;drain_index<=0;
                            command_address<=base_latched+next_block[ADDR_BITS-1:0];command_active<=1;state<=LOAD_COLOR;
                        end
                    end else drain_index<=drain_index+1'b1;
                end
                default: begin state<=FAULT;command_active<=0;end
            endcase
        end
    end
endmodule
