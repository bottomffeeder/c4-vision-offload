

module camera_snapshot_timing (
    input wire clk, reset_n, camera_vsync,
    input wire writer_start, writer_done, writer_valid,
    output logic [31:0] capture_cycles, frame_period_cycles,
    output logic timing_valid
);
    (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED", preserve *)
    logic vsync_meta, vsync_sync;
    logic vsync_previous, saw_sync, have_start, have_period;
    logic capturing;
    logic [31:0] period_timer, last_period, capture_timer, selected_period;
    wire frame_edge = saw_sync && vsync_sync && !vsync_previous;
    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            vsync_meta<=1; vsync_sync<=1; vsync_previous<=1;
            saw_sync<=0; have_start<=0; have_period<=0; capturing<=0;
            period_timer<=0; last_period<=0; capture_timer<=0; selected_period<=0;
            capture_cycles<=0; frame_period_cycles<=0; timing_valid<=0;
        end else begin
            vsync_meta<=camera_vsync; vsync_sync<=vsync_meta;
            vsync_previous<=vsync_sync;
            if (!vsync_sync) saw_sync<=1;
            if (have_start && period_timer!=32'hffffffff) period_timer<=period_timer+1'b1;
            if (frame_edge) begin
                have_start<=1; period_timer<=0;
                if (have_start && period_timer!=32'hffffffff) begin
                    last_period<=period_timer+1'b1; have_period<=1;
                end else have_period<=0;
            end
            if (writer_start) begin
                capturing<=1; capture_timer<=0; timing_valid<=0;

                selected_period<=have_period ? last_period : 32'd0;
            end else if (capturing) begin
                if (capture_timer!=32'hffffffff) capture_timer<=capture_timer+1'b1;
                if (writer_done) begin
                    capturing<=0;
                    capture_cycles<=capture_timer+1'b1;
                    frame_period_cycles<=selected_period;
                    timing_valid<=writer_valid && selected_period!=0 &&
                                  capture_timer!=32'hffffffff;
                end
            end
        end
    end
endmodule
