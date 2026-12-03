

module c4_background_row_reader #(
    parameter integer ROW_WORDS=640,MAX_PENDING=16,WATCHDOG_CYCLES=50000000
) (
    input wire clk,reset_n,start,abort,
    input wire [23:0] base_word,
    output wire busy,
    output logic done,passed,failed,
    output logic [1:0] failure_code,
    output logic [23:0] failure_address,
    output wire data_valid,
    input wire data_ready,
    output wire [15:0] data,
    output wire [23:0] av_address,
    output wire av_read,
    input wire av_waitrequest,av_readdatavalid,
    input wire [15:0] av_readdata
);
    localparam integer CB=$clog2(ROW_WORDS+1),WB=$clog2(WATCHDOG_CYCLES+1);
    logic active,command_active;
    logic [CB-1:0] issued,returned;
    logic [4:0] pending;
    logic [23:0] command_address;
    logic [WB-1:0] watchdog;
    wire fire=command_active && !av_waitrequest;
    wire reply=active && av_readdatavalid && (pending!=0 || fire);
    wire [CB:0] issued_after={1'b0,issued}+(fire ? (CB+1)'(1) : (CB+1)'(0));
    wire [5:0] pending_after={1'b0,pending}+6'(fire)-6'(reply);
    wire protocol_fault=(av_readdatavalid && !reply) || (reply && (!data_ready || returned>=ROW_WORDS));
    wire watching=command_active || pending!=0;
    wire progress=fire || reply;
    assign busy=active;
    assign av_read=command_active;
    assign av_address=command_address;
    assign data_valid=reply && !failed && !abort;
    assign data=av_readdata;
    initial if(ROW_WORDS<1 || ROW_WORDS>640 || MAX_PENDING<1 || MAX_PENDING>16 || WATCHDOG_CYCLES<1)
        $fatal(1,"Invalid direct background row reader parameters");
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            active<=0;command_active<=0;issued<=0;returned<=0;pending<=0;command_address<=0;watchdog<=0;
            done<=0;passed<=0;failed<=0;failure_code<=0;failure_address<=0;
        end else begin
            done<=0;
            if(failed) begin
                if(fire) command_active<=0;
            end else if(abort || protocol_fault || (active && watching && !progress && watchdog==WATCHDOG_CYCLES-1)) begin
                active<=1;failed<=1;passed<=0;done<=1;
                failure_code<=abort ? 2'd1 : protocol_fault ? 2'd2 : 2'd3;
                failure_address<=command_address;
                if(fire) command_active<=0;
            end else if(start && !active) begin
                issued<=0;returned<=0;pending<=0;command_address<=base_word;watchdog<=0;passed<=0;
                if(64'(base_word)+64'(ROW_WORDS)>(64'd1<<24)) begin
                    active<=1;failed<=1;done<=1;failure_code<=1;failure_address<=base_word;command_active<=0;
                end else begin active<=1;command_active<=1;end
            end else if(active) begin
                if(!watching || progress) watchdog<=0;
                else watchdog<=watchdog+1'b1;
                pending<=pending_after[4:0];
                if(fire) issued<=issued_after[CB-1:0];

                if(!command_active || fire) begin
                    command_active<=issued_after<ROW_WORDS && pending_after<MAX_PENDING;
                    if(fire) command_address<=command_address+1'b1;
                end
                if(reply) begin
                    returned<=returned+1'b1;
                    if(returned==ROW_WORDS-1) begin active<=0;command_active<=0;passed<=1;done<=1;end
                end
            end
        end
    end
endmodule
