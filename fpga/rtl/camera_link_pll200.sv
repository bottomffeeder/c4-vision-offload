

module camera_link_pll200 (
    input wire clk_50, async_reset_n,
    output wire clk_sample, clk_link, locked
);
    wire [5:0] pll_clocks;
    altpll #(
        .intended_device_family("Cyclone 10 LP"),
        .operation_mode("NORMAL"), .pll_type("AUTO"),
        .compensate_clock("CLK0"), .inclk0_input_frequency(20000),
        .clk0_multiply_by(4), .clk0_divide_by(1),
        .clk0_duty_cycle(50), .clk0_phase_shift("0"),
        .clk1_multiply_by(4), .clk1_divide_by(1),
        .clk1_duty_cycle(50), .clk1_phase_shift("0"),
        .width_clock(6), .lpm_type("altpll"),
        .port_inclk0("PORT_USED"), .port_inclk1("PORT_UNUSED"),
        .port_areset("PORT_USED"), .port_locked("PORT_USED"),
        .port_clk0("PORT_USED"), .port_clk1("PORT_USED"),
        .port_phasecounterselect("PORT_UNUSED"), .port_phaseupdown("PORT_UNUSED"),
        .port_phasestep("PORT_UNUSED"), .port_phasedone("PORT_UNUSED"),
        .port_scanclk("PORT_UNUSED"), .port_scanaclr("PORT_UNUSED"),
        .port_scanclkena("PORT_UNUSED"), .port_scanread("PORT_UNUSED"),
        .port_scanwrite("PORT_UNUSED"), .port_configupdate("PORT_UNUSED")
    ) pll (
        .inclk({1'b0,clk_50}), .areset(!async_reset_n),
        .pllena(1'b1), .pfdena(1'b1), .clkena(6'b111111),
        .extclkena(4'b1111), .clkswitch(1'b0), .fbin(1'b1),
        .scanclk(1'b0), .scanaclr(1'b0), .scanclkena(1'b0),
        .scanread(1'b0), .scanwrite(1'b0), .scandata(1'b0),
        .phasecounterselect(4'b0), .phaseupdown(1'b0), .phasestep(1'b0),
        .configupdate(1'b0), .clk(pll_clocks), .locked(locked)
    );
    assign clk_sample=pll_clocks[0];
    assign clk_link=pll_clocks[1];
endmodule
