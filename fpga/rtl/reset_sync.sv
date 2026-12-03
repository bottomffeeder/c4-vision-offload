
module reset_sync (
    input logic clk, async_reset_n,
    output wire reset_n
);
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *)
    logic [1:0] stages;
    always_ff @(posedge clk or negedge async_reset_n)
        if (!async_reset_n) stages <= 2'b00;
        else stages <= {stages[0], 1'b1};
    assign reset_n = stages[1];
endmodule
