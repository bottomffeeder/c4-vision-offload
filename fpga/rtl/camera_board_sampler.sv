

module camera_board_sampler (
    input wire clk, reset_n,
    input wire camera_pclk, camera_href, camera_vsync,
    input wire [7:0] camera_data,
    output logic byte_valid,
    output logic sampled_href, sampled_vsync,
    output logic [7:0] sampled_data
);
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic pclk_meta, pclk_sync;
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic [9:0] bus_meta, bus_sync;
    logic accepted_level, candidate_seen;
    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            pclk_meta<=0;pclk_sync<=0;
            bus_meta<=10'b10_00000000;bus_sync<=10'b10_00000000;
            accepted_level<=0;candidate_seen<=0;
            byte_valid<=0;sampled_href<=0;sampled_vsync<=1;sampled_data<=0;
        end else begin
            pclk_meta<=camera_pclk;pclk_sync<=pclk_meta;
            bus_meta<={camera_vsync,camera_href,camera_data};bus_sync<=bus_meta;
            byte_valid<=0;
            if (pclk_sync==accepted_level) candidate_seen<=0;
            else if (!candidate_seen) candidate_seen<=1;
            else begin
                accepted_level<=pclk_sync;candidate_seen<=0;
                if (pclk_sync) begin
                    {sampled_vsync,sampled_href,sampled_data}<=bus_sync;
                    byte_valid<=1;
                end
            end
        end
    end
endmodule
