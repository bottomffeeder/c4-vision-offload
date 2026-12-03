

module c4_sdram_row_plan #(
    parameter integer BANK_SET=0
) (
    input  wire [23:0] address,
    input  wire [3:0]  open_banks,
    input  wire [51:0] open_rows,
    input  wire        write,
    output wire [2:0]  command,
    output wire        row_hit
);
    wire [12:0] row={address[23:21],address[18:9]};
    wire bank_open;
    wire [12:0] open_row;
    generate
    if(BANK_SET==1) begin: background_banks

        assign bank_open=address[9] ? open_banks[3] : open_banks[0];
        assign open_row=address[9] ? open_rows[39+:13] : open_rows[0+:13];
    end else if(BANK_SET==2) begin: frame_banks

        assign bank_open=address[20] ? open_banks[2] : open_banks[1];
        assign open_row=address[20] ? open_rows[26+:13] : open_rows[13+:13];
    end else begin: all_banks
        wire [1:0] group=address[20:19];
        wire [1:0] bank=address[9] && (group==0 || group==3) ? ~group : group;
        assign bank_open=open_banks[bank];
        assign open_row=open_rows[13*bank+:13];
    end
    endgenerate
    assign row_hit=bank_open && open_row==row;
    assign command=row_hit ? (write ? 3'b100 : 3'b101) :
                             (bank_open ? 3'b010 : 3'b011);
endmodule
