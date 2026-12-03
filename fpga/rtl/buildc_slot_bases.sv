
module buildc_slot_bases #(
    parameter integer FRAME_SLOTS=1,
    parameter logic [23:0] SLOT0=24'h080000,
    parameter logic [23:0] SLOT1=24'h100000
) (
    input wire write_slot, scan_slot, offered_slot,
    output wire [23:0] write_base, scan_base, offered_base,
    output wire invalid_slot
);
    assign write_base=write_slot ? SLOT1 : SLOT0;
    assign scan_base=scan_slot ? SLOT1 : SLOT0;
    assign offered_base=offered_slot ? SLOT1 : SLOT0;
    assign invalid_slot=FRAME_SLOTS==1 && (write_slot || scan_slot || offered_slot);
    initial begin
        if(FRAME_SLOTS!=1 && FRAME_SLOTS!=2) $fatal(1,"FRAME_SLOTS must be1 or2");
    end
endmodule
