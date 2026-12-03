create_clock -name clk -period 20.000 [get_ports {clk}]
derive_pll_clocks

create_generated_clock -name sdram_clk -source [get_ports {clk}] -divide_by 1 -invert [get_ports {sdram_clk}]

set camera_clock_register [get_registers {cam_xclk*}]
if {[get_collection_size $camera_clock_register] != 1} {
    error "Camera forwarded clock must match exactly one preserved register"
}
create_generated_clock -name cam_xclk -source [get_ports {clk}] -divide_by 2 $camera_clock_register

set fifo_write_gray [get_registers {*pixel_fifo|wr_gray[*]}]
set fifo_read_gray [get_registers {*pixel_fifo|rd_gray[*]}]
set fifo_write_sync [get_registers {*pixel_fifo|wr_gray_rd_sync1[*]}]
set fifo_read_sync [get_registers {*pixel_fifo|rd_gray_wr_sync1[*]}]
foreach collection [list $fifo_write_gray $fifo_read_gray $fifo_write_sync $fifo_read_sync] {
    if {[get_collection_size $collection] != 11} {
        error "FIFO pointer timing constraint must match all 11 pointer bits"
    }
}
foreach {source_regs destination_regs} [list \
        $fifo_write_gray $fifo_write_sync $fifo_read_gray $fifo_read_sync] {
    set_max_delay 16.000 -from $source_regs -to $destination_regs

    set_net_delay -max 16.000 -from $source_regs -to $destination_regs
    set_max_skew 16.000 -from $source_regs -to $destination_regs
}
set sccb_input_stage [get_registers {*|sda_sync[0]}]
if {[get_collection_size $sccb_input_stage] != 1} {
    error "SCCB input synchronization must retain exactly one first stage"
}
set_false_path -from [get_ports {cam_siod}] -to $sccb_input_stage

set_input_delay  -clock [get_clocks {sdram_clk}] -max 5.000 [get_ports {sdram_dq[*]}]
set_input_delay  -clock [get_clocks {sdram_clk}] -min 3.000 [get_ports {sdram_dq[*]}]
set_output_delay -clock [get_clocks {sdram_clk}] -max 1.500 [get_ports {sdram_addr[*] sdram_ba[*] sdram_cas_n sdram_ras_n sdram_we_n sdram_cs_n sdram_cke sdram_dqm[*] sdram_dq[*]}]
set_output_delay -clock [get_clocks {sdram_clk}] -min -0.800 [get_ports {sdram_addr[*] sdram_ba[*] sdram_cas_n sdram_ras_n sdram_we_n sdram_cs_n sdram_cke sdram_dqm[*] sdram_dq[*]}]

set_false_path -to [get_ports {status_led_n}]
derive_clock_uncertainty

set req_stage [get_registers {*|req_meta}]
if {[get_collection_size $req_stage]!=1} {error "Expected one parallel request first stage"}
set_false_path -from [get_ports parallel_req] -to $req_stage
set_false_path -from [get_ports button_reset_n]
set pi_reset_input_stage [get_registers {pi_reset_sync[0]}]
if {[get_collection_size $pi_reset_input_stage]!=1} {error "Pi reset first-stage endpoint missing"}
set_false_path -from [get_ports pi_reset_n] -to $pi_reset_input_stage
set pi_reset_src [get_registers {pi_reset_asserted}]
set pi_reset_async_dst [get_registers {
    *system_reset|stages[*]
    *camera_fast_input.bridge|*sample_reset|stages[*]
    *shared_clock_source|*pll_lock_sync
    camera_ready_sync[*]
    *camera_fast_input.bridge|*byte_fifo|wr_reset_pipe[*]
    *camera_fast_input.bridge|*byte_fifo|rd_reset_pipe[*]
    *parallel_snapshot.byte_link|*source_reset|stages[*]
    *parallel_snapshot.byte_link|*link_reset|stages[*]
    *parallel_snapshot.byte_link|*output_queue|wr_reset_pipe[*]
    *parallel_snapshot.byte_link|*output_queue|rd_reset_pipe[*]
    *camera_to_memory_adapter|cam_reset_pipe[*]
    *camera_to_memory_adapter|mem_reset_pipe[*]
    *camera_to_memory_adapter|*pixel_fifo|wr_reset_pipe[*]
    *camera_to_memory_adapter|*pixel_fifo|rd_reset_pipe[*]
}]
if {[get_collection_size $pi_reset_src]!=1} {error "Expected one pi_reset_asserted"}
if {[get_collection_size $pi_reset_async_dst]!=27} {error "Expected 27 async reset endpoints"}
set_false_path -from $pi_reset_src -to $pi_reset_async_dst
set_max_delay 4.000 -from [all_registers] -to [get_ports {parallel_data[*] parallel_ack}]
set_min_delay 0.000 -from [all_registers] -to [get_ports {parallel_data[*] parallel_ack}]

set cadence_stage [get_registers {*measure_timing*timing_monitor*|vsync_meta}]
if {[get_collection_size $cadence_stage]!=1} {error "Expected one camera cadence first stage"}
set_false_path -from [get_ports cam_vsync] -to $cadence_stage

set stream_capture_stage [get_registers {capture_request_sync[0]}]
if {[get_collection_size $stream_capture_stage]!=1} {error "Expected one recapture request first stage"}

set board_pclk_meta [get_registers {*camera_fast_input*sampler*pclk_meta}]
set board_bus_meta [get_registers {*camera_fast_input*sampler*bus_meta[*]}]
if {[get_collection_size $board_pclk_meta]!=1 || [get_collection_size $board_bus_meta]!=10} {
    error "Board sampler first stages missing"
}
set_false_path -from [get_ports cam_pclk] -to $board_pclk_meta
set_false_path -from [get_ports {cam_data[*] cam_href cam_vsync}] -to $board_bus_meta

set byte_write_gray [get_registers {*camera_fast_input*byte_fifo|wr_gray_advertised[*]}]
set byte_read_gray [get_registers {*camera_fast_input*byte_fifo|rd_gray[*]}]
set byte_write_sync [get_registers {*camera_fast_input*byte_fifo|wr_gray_rd_sync1[*]}]
set byte_read_sync [get_registers {*camera_fast_input*byte_fifo|rd_gray_wr_sync1[*]}]
foreach collection [list $byte_write_gray $byte_read_gray $byte_write_sync $byte_read_sync] {
    if {[get_collection_size $collection]!=6} {error "Expected six byte FIFO pointer bits"}
}
foreach {source_regs target_regs} [list $byte_write_gray $byte_write_sync $byte_read_gray $byte_read_sync] {
    set_max_delay 5.000 -from $source_regs -to $target_regs
    set_net_delay -max 3.000 -from $source_regs -to $target_regs
    set_max_skew 4.000 -from $source_regs -to $target_regs
}
set ready_stage [get_registers {camera_ready_sync[0]}]
if {[get_collection_size $ready_stage]!=1} {error "Expected one readiness first stage"}
set_false_path -to $ready_stage

set link_write_gray [get_registers {*byte_link*output_queue|wr_gray[*]}]
set link_read_gray [get_registers {*byte_link*output_queue|rd_gray_advertised[*]}]
set link_write_sync [get_registers {*byte_link*output_queue|wr_gray_rd_sync1[*]}]
set link_read_sync [get_registers {*byte_link*output_queue|rd_gray_wr_sync1[*]}]
foreach collection [list $link_write_gray $link_read_gray $link_write_sync $link_read_sync] {
    if {[get_collection_size $collection]!=10} {error "Expected ten output queue pointer bits"}
}
foreach {source_regs target_regs} [list $link_write_gray $link_write_sync $link_read_gray $link_read_sync] {
    set_max_delay 5.000 -from $source_regs -to $target_regs
    set_net_delay -max 3.000 -from $source_regs -to $target_regs
    set_max_skew 4.000 -from $source_regs -to $target_regs
}

set_false_path -from [get_ports {parallel_mode0 parallel_mode1}]
