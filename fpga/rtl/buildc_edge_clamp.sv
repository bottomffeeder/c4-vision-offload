
module buildc_edge_clamp #(
    parameter integer IMG_WIDTH=640,IMG_HEIGHT=480,MARGIN=16
)(
    input wire [128:0] original_record,
    input wire edge_valid,
    input wire [9:0] edge_x0,edge_x1,
    input wire [8:0] edge_y0,edge_y1,
    output logic [128:0] result_record,
    output logic changed
);
    logic found,projection;
    logic [18:0] count;
    logic [15:0] rows,cols;
    logic [9:0] rx0,rx1,x0,x1,nx0,nx1,ex0,ex1;
    logic [8:0] ry0,ry1,y0,y1,ny0,ny1,ey0,ey1;
    always_comb begin
        {found,projection,count,rows,cols,rx0,ry0,rx1,ry1,x0,y0,x1,y1}=original_record;
        ex0=edge_x0<MARGIN ? 0:edge_x0-10'(MARGIN);
        ey0=edge_y0<MARGIN ? 0:edge_y0-9'(MARGIN);
        ex1=integer'(edge_x1)+MARGIN>=IMG_WIDTH ? 10'(IMG_WIDTH-1):edge_x1+10'(MARGIN);
        ey1=integer'(edge_y1)+MARGIN>=IMG_HEIGHT ? 9'(IMG_HEIGHT-1):edge_y1+9'(MARGIN);

        if(rx0<=1) ex0=0;
        if(ry0<=1) ey0=0;
        if(integer'(rx1)>=IMG_WIDTH-2) ex1=10'(IMG_WIDTH-1);
        if(integer'(ry1)>=IMG_HEIGHT-2) ey1=9'(IMG_HEIGHT-1);
        nx0=x0>ex0 ? x0:ex0;ny0=y0>ey0 ? y0:ey0;
        nx1=x1<ex1 ? x1:ex1;ny1=y1<ey1 ? y1:ey1;
        changed=found && edge_valid && nx0<=nx1 && ny0<=ny1 && {nx0,ny0,nx1,ny1}!={x0,y0,x1,y1};
        result_record=original_record;
        if(changed) result_record[37:0]={nx0,ny0,nx1,ny1};
    end
endmodule
