

module buildc_edge_box #(
    parameter integer IMG_WIDTH=640,IMG_HEIGHT=480,EDGE_T=96,EDGE_Q=8
)(
    input wire clk,reset_n,prepare,accept,last_pixel,result_taken,source_error,
    input wire [15:0] rgb,
    input wire [7:0] background,
    input wire [9:0] x,
    input wire [8:0] y,
    output wire ready,
    output logic result_valid,box_valid,failed,
    output logic [9:0] x0,x1,
    output logic [8:0] y0,y1
);
    import pixel_math_pkg::*;
    typedef enum logic [2:0] {IDLE,CLEAR,RUN,SCAN,RESULT,FAULT} state_t;
    state_t state;
    (* ramstyle="M9K" *) logic [7:0] l1[0:IMG_WIDTH-1],l2[0:IMG_WIDTH-1];
    (* ramstyle="M9K" *) logic [7:0] b1[0:IMG_WIDTH-1],b2[0:IMG_WIDTH-1];
    (* ramstyle="M9K" *) logic [3:0] columns[0:IMG_WIDTH-1];
    logic [7:0] ql1,ql2,qb1,qb2,pl,pb;
    logic [7:0] lt0,lt1,lm0,lm1,lb0,lb1,bt0,bt1,bm0,bm1,bb0,bb1;
    logic pv,plast,scan_valid;
    logic cp_valid,cp_first,cp_rowlast,cp_last;
    logic [9:0] cp_x;
    logic [8:0] cp_y;
    logic [10:0] energy_l,energy_b;
    logic [9:0] px,clear_index,scan_index,scan_return;
    logic [8:0] py;
    logic [3:0] col_q,row_count;
    logic rows_found,cols_found;
    function automatic [10:0] energy(input [7:0] a,b,c,d,f,g,h,i);
        integer gx,gy;
        begin
            gx=integer'(c)+2*integer'(f)+integer'(i)-integer'(a)-2*integer'(d)-integer'(g);
            gy=integer'(g)+2*integer'(h)+integer'(i)-integer'(a)-2*integer'(b)-integer'(c);
            energy=11'((gx<0 ? -gx:gx)+(gy<0 ? -gy:gy));
        end
    endfunction
    wire [10:0] el=energy(lt0,lt1,ql2,lm0,ql1,lb0,lb1,pl);
    wire [10:0] eb=energy(bt0,bt1,qb2,bm0,qb1,bb0,bb1,pb);
    wire [10:0] difference=energy_l>energy_b ? energy_l-energy_b:energy_b-energy_l;
    wire interior=px>=2 && py>=2;
    wire changed=cp_valid && difference>=EDGE_T;
    wire [4:0] row_next={1'b0,row_count}+5'(changed);
    wire [9:0] col_address=state==SCAN ? scan_index : px==0 ? 10'd0 : px-1'b1;
    assign ready=state==RUN && !failed;

    always_ff @(posedge clk) begin
        ql1<=l1[x];ql2<=l2[x];qb1<=b1[x];qb2<=b2[x];
        col_q<=columns[col_address];
        if(state==CLEAR) columns[clear_index]<=0;
        else if(state==RUN && cp_valid) columns[cp_x]<=col_q>=EDGE_Q ? 4'(EDGE_Q) : col_q+4'(changed);
        if(state==RUN && pv) begin
            l1[px]<=pl;l2[px]<=ql1;b1[px]<=pb;b2[px]<=qb1;
        end
    end
    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            state<=IDLE;pv<=0;plast<=0;px<=0;py<=0;pl<=0;pb<=0;
            clear_index<=0;scan_index<=0;scan_return<=0;scan_valid<=0;
            cp_valid<=0;cp_first<=0;cp_rowlast<=0;cp_last<=0;cp_x<=0;cp_y<=0;energy_l<=0;energy_b<=0;
            row_count<=0;rows_found<=0;cols_found<=0;result_valid<=0;box_valid<=0;failed<=0;
            x0<=0;x1<=0;y0<=0;y1<=0;
            lt0<=0;lt1<=0;lm0<=0;lm1<=0;lb0<=0;lb1<=0;
            bt0<=0;bt1<=0;bm0<=0;bm1<=0;bb0<=0;bb1<=0;
        end else if(!failed) begin
            pv<=accept && state==RUN;plast<=last_pixel;
            cp_valid<=pv && interior && state==RUN;
            cp_first<=px==2;cp_rowlast<=px==IMG_WIDTH-1;cp_last<=pv && plast;
            cp_x<=px-1'b1;cp_y<=py-1'b1;
            energy_l<=el;energy_b<=eb;
            if(accept) begin px<=x;py<=y;pl<=rgb565_luma(rgb);pb<=background;end
            if(source_error || (accept && state!=RUN)) begin failed<=1;state<=FAULT;result_valid<=0;end
            else if(prepare) begin
                if(state!=IDLE) begin failed<=1;state<=FAULT;end
                else begin
                    state<=CLEAR;clear_index<=0;pv<=0;cp_valid<=0;cp_last<=0;rows_found<=0;cols_found<=0;
                    row_count<=0;box_valid<=0;result_valid<=0;x0<=0;x1<=0;y0<=0;y1<=0;
                end
            end else case(state)
                IDLE: ;
                CLEAR: if(clear_index==IMG_WIDTH-1) state<=RUN;else clear_index<=clear_index+1'b1;
                RUN: begin
                    if(cp_valid) begin
                        if(cp_first) row_count<=4'(changed);
                        else if(changed && row_count<EDGE_Q) row_count<=row_count+1'b1;
                        if(cp_rowlast && row_next>=EDGE_Q) begin
                            if(!rows_found) y0<=cp_y;
                            y1<=cp_y;rows_found<=1;
                        end
                    end
                    if(cp_last) begin state<=SCAN;scan_index<=0;scan_valid<=0;end
                    if(pv) begin
                    if(px==0) begin
                        lt0<=0;lt1<=ql2;lm0<=0;lm1<=ql1;lb0<=0;lb1<=pl;
                        bt0<=0;bt1<=qb2;bm0<=0;bm1<=qb1;bb0<=0;bb1<=pb;
                    end else begin
                        lt0<=lt1;lt1<=ql2;lm0<=lm1;lm1<=ql1;lb0<=lb1;lb1<=pl;
                        bt0<=bt1;bt1<=qb2;bm0<=bm1;bm1<=qb1;bb0<=bb1;bb1<=pb;
                    end
                    end
                end
                SCAN: begin
                    scan_valid<=1;scan_return<=scan_index;
                    if(scan_index<IMG_WIDTH-1) scan_index<=scan_index+1'b1;
                    if(scan_valid) begin
                        if(col_q>=EDGE_Q) begin
                            if(!cols_found) x0<=scan_return;
                            x1<=scan_return;cols_found<=1;
                        end
                        if(scan_return==IMG_WIDTH-1) begin
                            box_valid<=rows_found && (cols_found || col_q>=EDGE_Q);
                            result_valid<=1;state<=RESULT;
                        end
                    end
                end
                RESULT: if(result_taken) begin state<=IDLE;result_valid<=0;end
                default: begin failed<=1;state<=FAULT;end
            endcase
        end
    end
endmodule
