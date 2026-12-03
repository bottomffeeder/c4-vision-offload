

module c4_crop_buffer #(
    parameter integer ADDR_BITS=24,
    parameter integer WATCHDOG_CYCLES=50000000,
    parameter integer FIFO_BITS=9,
    parameter integer MAX_PENDING=16,
    parameter integer ROW_STRIDE=640
) (
    input wire clk,reset_n,start,
    input wire [ADDR_BITS-1:0] base_word,
    input wire [ADDR_BITS:0] word_count,
    input wire [8:0] row_count,
    output wire busy,
    output logic done,passed,failed,
    output logic [1:0] failure_code,
    output logic [ADDR_BITS-1:0] failure_address,
    output wire data_valid,
    input wire data_ready,
    output wire [15:0] data,
    output wire [ADDR_BITS-1:0] data_address,av_address,
    output wire av_read,
    input wire av_waitrequest,av_readdatavalid,
    input wire [15:0] av_readdata
);
    localparam integer DEPTH=1<<FIFO_BITS;
    localparam integer WB=WATCHDOG_CYCLES<2 ? 1 : $clog2(WATCHDOG_CYCLES);
    logic active,command_active;
    logic [ADDR_BITS-1:0] issue_base,delivery_base,command_address;
    logic [ADDR_BITS:0] row_length,issue_column,delivery_column;
    logic [8:0] issue_rows,delivery_rows;
    wire issue_row_end=issue_column==row_length-1'b1;
    wire delivery_row_end=delivery_column==row_length-1'b1;
    wire [63:0] end_exclusive=64'(base_word)+64'(word_count)+
        64'(ROW_STRIDE)*(64'(row_count)-64'd1);
    logic [FIFO_BITS-1:0] wr_ptr,rd_ptr;
    logic [FIFO_BITS:0] fill_count,pending_count;
    logic [WB-1:0] watchdog;

    (* ramstyle="M9K" *) logic [15:0] storage[0:DEPTH-1];
    logic [15:0] ram_q,forward_data;
    logic forward_valid,head_valid;
    wire read_fire=command_active && !av_waitrequest;
    wire reply_fire=av_readdatavalid && (pending_count!=0 || read_fire);
    wire pop=data_valid && data_ready;
    wire [FIFO_BITS-1:0] next_rd_ptr=rd_ptr+FIFO_BITS'(pop);
    wire [FIFO_BITS+1:0] next_fill={1'b0,fill_count}+(FIFO_BITS+2)'(reply_fire)-(FIFO_BITS+2)'(pop);
    always_ff @(posedge clk) begin
        ram_q<=storage[next_rd_ptr];
        if(active && !failed && reply_fire) storage[wr_ptr]<=av_readdata;
        forward_data<=av_readdata;
        forward_valid<=active && !failed && reply_fire && wr_ptr==next_rd_ptr;
    end
    assign busy=active;
    assign av_read=command_active;
    assign av_address=command_address;
    assign data_valid=active && !failed && head_valid;
    assign data=forward_valid ? forward_data:ram_q;
    assign data_address=delivery_base+delivery_column[ADDR_BITS-1:0];
    wire all_issued=issue_rows==0 || (read_fire && issue_row_end && issue_rows==1);
    wire [FIFO_BITS+1:0] reserved_after={1'b0,fill_count}+{1'b0,pending_count}+
        (read_fire ? (FIFO_BITS+2)'(1) : (FIFO_BITS+2)'(0))-
        (pop ? (FIFO_BITS+2)'(1) : (FIFO_BITS+2)'(0));
    wire [FIFO_BITS+1:0] pending_after={1'b0,pending_count}+
        (read_fire ? (FIFO_BITS+2)'(1) : (FIFO_BITS+2)'(0))-
        (reply_fire ? (FIFO_BITS+2)'(1) : (FIFO_BITS+2)'(0));
    wire memory_wait=command_active || pending_count!=0;
    wire progress=read_fire || reply_fire || pop;
    wire protocol_fault=(av_readdatavalid && !reply_fire) ||
                        (reply_fire && fill_count==DEPTH && !pop);
    initial begin
        if(ADDR_BITS<1 || ADDR_BITS>32 || FIFO_BITS!=9 ||
           MAX_PENDING<1 || MAX_PENDING>DEPTH || WATCHDOG_CYCLES<1 || ROW_STRIDE<1)
            $fatal(1,"Invalid prefetch parameters");
    end
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            active<=0;command_active<=0;issue_base<=0;delivery_base<=0;command_address<=0;
            row_length<=0;issue_column<=0;delivery_column<=0;issue_rows<=0;delivery_rows<=0;
            wr_ptr<=0;rd_ptr<=0;
            fill_count<=0;pending_count<=0;watchdog<=0;head_valid<=0;
            done<=0;passed<=0;failed<=0;failure_code<=0;failure_address<=0;
        end else begin
            done<=0;
            if(!active && start) begin
                issue_base<=base_word;delivery_base<=base_word;command_address<=base_word;
                row_length<=word_count;issue_column<=0;delivery_column<=0;
                issue_rows<=row_count;delivery_rows<=row_count;wr_ptr<=0;rd_ptr<=0;
                fill_count<=0;pending_count<=0;watchdog<=0;head_valid<=0;
                passed<=0;failed<=0;failure_code<=0;failure_address<=0;
                if(row_count==0 || word_count==0 || (row_count>1 && word_count>ROW_STRIDE) ||
                   end_exclusive>(64'd1<<ADDR_BITS)) begin
                    failed<=1;done<=1;failure_code<=1;command_active<=0;
                end else begin active<=1;command_active<=1;end
            end else if(active) begin
                if(failed) begin

                    if(read_fire) command_active<=0;
                end else if(protocol_fault ||
                            (memory_wait && !progress && watchdog==WATCHDOG_CYCLES-1)) begin
                    failed<=1;done<=1;passed<=0;
                    failure_code<=protocol_fault ? 2'd2 : 2'd3;
                    failure_address<=command_address;
                    if(read_fire) command_active<=0;
                end else begin
                    if(!memory_wait || progress) watchdog<=0;
                    else watchdog<=watchdog+1'b1;

                    if(read_fire) begin
                        if(issue_row_end) begin
                            issue_base<=issue_base+ADDR_BITS'(ROW_STRIDE);
                            issue_column<=0;
                            issue_rows<=issue_rows-1'b1;
                            command_address<=issue_base+ADDR_BITS'(ROW_STRIDE);
                        end else begin
                            issue_column<=issue_column+1'b1;
                            command_address<=command_address+1'b1;
                        end
                    end
                    if(!command_active || read_fire)
                        command_active<=!all_issued && reserved_after<DEPTH &&
                                        pending_after<MAX_PENDING;
                    pending_count<=pending_after[FIFO_BITS:0];
                    case({reply_fire,pop})
                        2'b10: fill_count<=fill_count+1'b1;
                        2'b01: fill_count<=fill_count-1'b1;
                        default: ;
                    endcase
                    head_valid<=next_fill!=0;
                    if(reply_fire) wr_ptr<=wr_ptr+1'b1;
                    if(pop) begin
                        rd_ptr<=rd_ptr+1'b1;
                        if(delivery_row_end) begin
                            delivery_base<=delivery_base+ADDR_BITS'(ROW_STRIDE);
                            delivery_column<=0;
                            delivery_rows<=delivery_rows-1'b1;
                            if(delivery_rows==1) begin
                                passed<=1;done<=1;active<=0;command_active<=0;
                            end
                        end else delivery_column<=delivery_column+1'b1;
                    end
                end
            end
        end
    end
endmodule
