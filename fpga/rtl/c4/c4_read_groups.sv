

module c4_read_groups (
    input  wire        clk, reset_n,
    input  wire        read,
    input  wire [23:0] address,
    output wire        waitrequest,
    output wire        group_valid,
    output wire [23:0] group_address,
    output wire [3:0]  group_lanes,
    input  wire        group_take
);
    logic [21:0] groups[0:3];
    logic [3:0] lanes[0:3];
    logic [1:0] head, tail;
    logic [2:0] count;
    logic [1:0] age, last_lane;
    logic closed;
    logic [21:0] head_address;
    logic [3:0] head_lanes;
    logic head_view_ready;
    wire [3:0] incoming_lane=4'b0001<<address[1:0];
    wire joins=count!=0 && !closed && groups[tail]==address[23:2] &&
        address[1:0]>last_lane;
    wire accept=read && !waitrequest;
    wire new_group=accept && !joins;
    wire pop=group_valid && group_take;
    wire [1:0] next_head=head+2'd1;
    wire [1:0] new_tail=count==0 ? head : tail+2'd1;

    assign waitrequest=!joins && count==4;
    assign group_valid=count!=0 && (count>1 || closed);

    assign group_address={head_view_ready ? head_address : groups[0],2'b00};
    assign group_lanes=head_view_ready ? head_lanes : lanes[0];

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            head<=0;tail<=0;count<=0;age<=0;last_lane<=0;closed<=1;
            head_view_ready<=0;
        end else begin
            case({new_group,pop})
                2'b10: count<=count+1'b1;
                2'b01: count<=count-1'b1;
                default: ;
            endcase
            if(pop) head<=next_head;
            if(new_group) begin
                groups[new_tail]<=address[23:2];
                lanes[new_tail]<=incoming_lane;
                tail<=new_tail;
                head_view_ready<=1;
            end else if(accept) lanes[tail]<=lanes[tail]|incoming_lane;

            if(accept) begin
                last_lane<=address[1:0];
                age<=0;
                closed<=address[1:0]==3;
            end else if(count!=0 && !closed) begin
                age<=age+1'b1;
                if(age==1) closed<=1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if(reset_n) begin
            if(pop) begin

                if(new_group && new_tail==next_head) begin
                    head_address<=address[23:2];
                    head_lanes<=incoming_lane;
                end else begin
                    head_address<=groups[next_head];
                    head_lanes<=accept && !new_group && tail==next_head ?
                        lanes[next_head]|incoming_lane : lanes[next_head];
                end
            end else if(new_group && new_tail==head) begin
                head_address<=address[23:2];
                head_lanes<=incoming_lane;
            end else if(accept && !new_group && tail==head) begin
                head_lanes<=lanes[head]|incoming_lane;
            end
        end
    end
endmodule
