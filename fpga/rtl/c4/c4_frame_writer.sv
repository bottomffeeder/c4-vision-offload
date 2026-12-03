
module c4_frame_writer (
    input wire          parallel_req,
    output wire [7:0]   parallel_data,
    output wire         parallel_ack,
    input wire          parallel_mode0, parallel_mode1,
    input  logic        clk,
    (* preserve *) output logic cam_xclk,
    output wire         cam_reset_n,
    output wire         cam_sioc,
    inout  wire         cam_siod,
    input  logic        cam_pclk,
    input  logic        button_reset_n,
    input  logic        pi_reset_n,
    input  logic        cam_vsync,
    input  logic        cam_href,
    input  logic [7:0]  cam_data,
    output wire [12:0]  sdram_addr,
    output wire [1:0]   sdram_ba,
    output wire         sdram_cas_n,
    output wire         sdram_cke,
    output wire         sdram_cs_n,
    output wire         sdram_clk,
    inout  wire [15:0]  sdram_dq,
    output wire [1:0]   sdram_dqm,
    output wire         sdram_ras_n,
    output wire         sdram_we_n,
    output wire         status_led_n
);

    localparam integer IMG_WIDTH=640, IMG_HEIGHT=480;
    localparam integer SETTLE_FRAMES=10, CAPTURE_TIMEOUT_CYCLES=150_000_000;
    localparam logic [24:0] SELF_TEST_WORDS=25'h0180000;
    localparam logic [23:0] FRAME_BASE_WORD=24'h080000, BACKGROUND_BASE_WORD=24'h000000;

    (* preserve, altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"" *)
    logic [1:0] pi_reset_sync = 2'b11;
    logic [15:0] pi_reset_low_count = 16'd0;
    logic pi_reset_asserted = 1'b0;
    always_ff @(posedge clk) begin
        pi_reset_sync <= {pi_reset_sync[0], pi_reset_n};
        if (pi_reset_sync[1]) begin
            pi_reset_low_count <= 16'd0;
            pi_reset_asserted <= 1'b0;
        end else if (pi_reset_low_count < 16'd50000) begin
            pi_reset_low_count <= pi_reset_low_count + 1'b1;
            if (pi_reset_low_count == 16'd49999)
                pi_reset_asserted <= 1'b1;
        end
    end
    wire reset_n = button_reset_n && !pi_reset_asserted;

    wire stream_capture_command, stream_capture_command_raw, stream_failed, stream_started;
    wire buildc_front_failed, buildc_front_ready, buildc_arm_ready, buildc_rgb_ready;
    wire buildc_bg_busy, buildc_bg_read, buildc_bg_urgent, buildc_arb_failed;
    wire [23:0] buildc_bg_address;
    wire [10:0] buildc_fifo_level, buildc_fifo_highwater;
    wire [7:0] buildc_background;
    wire [9:0] buildc_x;
    wire [8:0] buildc_y;
    wire [18:0] buildc_samples;
    wire signed [8:0] buildc_true_shift;
    wire buildc_median_done,buildc_median_valid, buildc_front_done, buildc_last, buildc_lane_start;
    wire [3:0] buildc_front_fault;
    wire buildc_lanes_ready,buildc_lanes_failed,buildc_result_valid,buildc_result_taken;
    wire buildc_hit,buildc_fallback,buildc_prev_used,buildc_fb_start,buildc_fb_ready,buildc_fb_owns;
    wire [128:0] buildc_record,buildc_selected_record;
    wire buildc_edge_ready,buildc_edge_valid,buildc_edge_failed,buildc_edge_changed;
    generate begin:edge_confirmation
        wire box_valid;
        wire [9:0] x0,x1;
        wire [8:0] y0,y1;
        buildc_edge_box #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT)) support (
            .clk,.reset_n(mem_reset_n),.prepare(buildc_lane_start),
            .accept(buildc_accept && buildc_capture_processing),.last_pixel(buildc_last),
            .result_taken(buildc_result_taken),.source_error(buildc_front_failed || buildc_arb_failed || engine_failed || frame_error),
            .rgb(writer_pixel_data),.background(buildc_background),.x(buildc_x),.y(buildc_y),
            .ready(buildc_edge_ready),.result_valid(buildc_edge_valid),.box_valid,.failed(buildc_edge_failed),.x0,.x1,.y0,.y1);
        buildc_edge_clamp #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT)) clamp (
            .original_record(buildc_record),.edge_valid(box_valid),.edge_x0(x0),.edge_y0(y0),.edge_x1(x1),.edge_y1(y1),
            .result_record(buildc_selected_record),.changed(buildc_edge_changed));
    end endgenerate
    wire signed [8:0] buildc_result_shift;
    wire [2:0] buildc_selected_lane;
    logic buildc_prepare;
    wire stream_frame_ready, stream_offered_slot, stream_write_slot,stream_scan_slot;
    wire [1:0] buildc_offered_mode;
    wire buildc_capture_processing,buildc_predictor_invalidate;
    logic [10:0] buildc_capture_highwater;
    logic buildc_fifo_guard_failed;
    wire [23:0] buildc_write_base, buildc_scan_base, buildc_offered_base;
    wire buildc_bad_slot;
    buildc_slot_bases #(.FRAME_SLOTS(2), .SLOT0(FRAME_BASE_WORD)) slot_addresses (
        .write_slot(stream_write_slot), .scan_slot(stream_scan_slot),
        .offered_slot(stream_offered_slot), .write_base(buildc_write_base),
        .scan_base(buildc_scan_base), .offered_base(buildc_offered_base), .invalid_slot(buildc_bad_slot));
    wire [31:0] stream_id, stream_capture_cycles, stream_period_cycles;
    wire [31:0] stream_debug_state;
    wire [447:0] parallel_fault_body;
    wire [23:0] link_base_word;
    wire [8:0] link_read_rows;
    wire c4_pixel_permit, c4_writer_fenced, c4_mem_initialized;
    wire [7:0] c4_writer_queued;
    wire link_selected_slot, link_packet_done;
    wire link_packet_start;
    wire writer_waitrequest;
    wire frontend_start,frontend_calibrate;
    wire [1:0] frontend_calibration_index;
    wire [31:0] frontend_background_crc;
    wire [479:0] frontend_roi_body;
    wire [31:0] buildc_frame_age_cycles;
    wire buildc_calibrated;
    assign stream_capture_command=stream_capture_command_raw;
    assign writer_pixel_ready=c4_pixel_permit && buildc_rgb_ready &&
        (!buildc_capture_processing || buildc_front_ready);
    wire buildc_accept=writer_pixel_valid && writer_pixel_ready;
    always_ff @(posedge clk or negedge mem_reset_n) begin
        if(!mem_reset_n) begin buildc_capture_highwater<=0;buildc_fifo_guard_failed<=0;end
        else begin
            if(buildc_fifo_level>=960) buildc_fifo_guard_failed<=1;
            if(writer_frame_start) buildc_capture_highwater<=buildc_fifo_level;
            else if(busy && buildc_fifo_level>buildc_capture_highwater) buildc_capture_highwater<=buildc_fifo_level;
        end
    end
    wire [23:0] av_address;
    wire        av_write;
    wire [1:0]  av_byteenable;
    wire [15:0] av_writedata;
    wire [23:0] buildc_c_address,buildc_l_address,buildc_f_address;
    wire buildc_c_read,buildc_c_write,buildc_l_read,buildc_f_read;
    wire [15:0] buildc_c_writedata;
    wire [3:0] buildc_reader_wait,buildc_reader_reply;
    wire buildc_c_busy,buildc_c_done,buildc_c_passed,buildc_c_failed;
    wire buildc_l_busy,buildc_l_done,buildc_l_passed,buildc_l_failed,buildc_l_valid;
    wire buildc_f_busy,buildc_f_done,buildc_f_passed,buildc_f_failed,buildc_f_valid;
    wire [15:0] buildc_l_data,buildc_f_data;
    wire [7:0] buildc_f_background;
    wire [15:0] memory_readdata;
    logic memory_test_passed, memory_test_failed;
    wire engine_passed, engine_failed;
    wire link_read_start, link_data_ready, link_read_error;
    wire [23:0] link_read_offset;
    wire [24:0] link_read_count;
    localparam integer FRAME_WORDS = IMG_WIDTH*IMG_HEIGHT;
    logic capture_pending, capture_request_toggle;
    wire capture_command=stream_capture_command;
    wire engine_data_valid;

    wire [15:0] engine_data;
    logic memory_test_started;
    logic [25:0] status_count;
    wire        writer_frame_start;
    wire        writer_frame_end;
    wire        writer_frame_abort;
    wire        writer_pixel_valid;
    wire [15:0] writer_pixel_data;
    wire        writer_pixel_ready;
    logic       camera_frame_start;
    logic       camera_frame_end;
    logic       camera_line_start;
    logic       camera_pixel_valid;
    logic [15:0] camera_pixel_rgb565;
    logic       camera_frame_error;
    wire fifo_full;
    wire fifo_overflow;
    wire adapter_error;
    wire adapter_internal_error, camera_input_overflow;
    wire camera_pll_locked;
    assign adapter_error=adapter_internal_error || camera_input_overflow;
    wire overflow_seen;
    wire [31:0] received_pixels, committed_pixels;
    wire pending_write, ending_frame, aborting_frame;

    logic busy;
    wire frame_done;
    wire frame_done_queued;
    logic writer_done_pending, calibration_done_pending;
    wire calibration_done_queued;
    assign frame_done=writer_done_pending && c4_writer_fenced;
    assign buildc_c_done=calibration_done_pending && c4_writer_fenced;
    always_ff @(posedge clk or negedge mem_reset_n) begin
        if(!mem_reset_n) begin writer_done_pending<=0;calibration_done_pending<=0;end
        else begin
            if(frame_done_queued) writer_done_pending<=1;
            else if(frame_done) writer_done_pending<=0;
            if(calibration_done_queued) calibration_done_pending<=1;
            else if(buildc_c_done) calibration_done_pending<=0;
        end
    end
    logic frame_error;
    logic frame_valid;
    wire mem_reset_n;
    wire camera_sample_clk, camera_link_clk, camera_link_pll_locked;

    camera_link_pll200 shared_clock_source (
        .clk_50(clk), .async_reset_n(reset_n),
        .clk_sample(camera_sample_clk), .clk_link(camera_link_clk),
        .locked(camera_link_pll_locked));
    localparam integer SETTLE_BITS = (SETTLE_FRAMES < 1) ? 1 : $clog2(SETTLE_FRAMES + 1);
    logic [SETTLE_BITS-1:0] settled_frames;
    logic capture_active, capture_finished;
    wire camera_config_done, camera_config_error;
    localparam integer CAPTURE_TIMER_BITS = (CAPTURE_TIMEOUT_CYCLES < 2) ?
                                             1 : $clog2(CAPTURE_TIMEOUT_CYCLES);
    logic [CAPTURE_TIMER_BITS-1:0] capture_timer;
    logic capture_timeout;
    wire capture_failure = capture_timeout || adapter_error || frame_error || stream_failed || buildc_front_failed || buildc_arb_failed || buildc_lanes_failed || buildc_fifo_guard_failed;
    wire [2:0] diagnostic_code = memory_test_failed ? 3'd1 :
                                camera_config_error ? 3'd2 :
                                capture_failure ? 3'd3 :
                                link_read_error ? 3'd4 : 3'd0;
    wire [3:0] led_phase = status_count[25:22];
    wire error_pulse = led_phase==0 ||
                       (diagnostic_code>=2 && led_phase==2) ||
                       (diagnostic_code>=3 && led_phase==4) ||
                       (diagnostic_code==4 && led_phase==6);
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *)
    logic [1:0] camera_ready_sync;
    wire camera_capture_reset_n = camera_ready_sync[1];

    reset_sync system_reset (.clk, .async_reset_n(reset_n), .reset_n(mem_reset_n));

    always_ff @(posedge clk or negedge mem_reset_n)
        if (!mem_reset_n) begin
            memory_test_started <= 1'b0;
            memory_test_passed <= 1'b0;
            memory_test_failed <= 1'b0;
            status_count <= '0;
        end else begin
            status_count <= status_count + 1'b1;

            if (!memory_test_passed) begin
                if (engine_failed) memory_test_failed <= 1'b1;
                else if (engine_passed) memory_test_passed <= 1'b1;
            end
            if (c4_mem_initialized) memory_test_started <= 1'b1;
        end

    sdram_memory_engine_frontend calibration_engine (
        .clk,.reset_n(mem_reset_n),.start((c4_mem_initialized && !memory_test_started) || frontend_start),
        .self_test(!memory_test_passed),.calibrate(frontend_calibrate),.compare_background(1'b0),
        .calibration_index(frontend_calibration_index),.background_crc(frontend_background_crc),
        .background_base_word(BACKGROUND_BASE_WORD),.background_luma(),
        .base_word(!memory_test_passed ? 24'd0 : buildc_scan_base),
        .word_count(!memory_test_passed ? SELF_TEST_WORDS : 25'(FRAME_WORDS)),
        .busy(buildc_c_busy),.done(calibration_done_queued),.passed(buildc_c_passed),.failed(buildc_c_failed),
        .failure_code(),.failure_address(),.failure_expected(),.failure_actual(),
        .data_valid(),.data_ready(1'b1),.data(),.data_address(),
        .av_address(buildc_c_address),.av_read(buildc_c_read),.av_write(buildc_c_write),.av_writedata(buildc_c_writedata),
        .av_waitrequest(buildc_reader_wait[3]),.av_readdatavalid(buildc_reader_reply[3]),.av_readdata(memory_readdata));
    c4_crop_buffer #(.ROW_STRIDE(IMG_WIDTH)) link_prefetch (
        .clk,.reset_n(mem_reset_n),.start(link_read_start),.base_word(link_base_word),.word_count(link_read_count),.row_count(link_read_rows),
        .busy(buildc_l_busy),.done(buildc_l_done),.passed(buildc_l_passed),.failed(buildc_l_failed),
        .failure_code(),.failure_address(),.data_valid(buildc_l_valid),.data_ready(link_data_ready),
        .data(buildc_l_data),.data_address(),.av_address(buildc_l_address),.av_read(buildc_l_read),
        .av_waitrequest(buildc_reader_wait[1]),.av_readdatavalid(buildc_reader_reply[1]),.av_readdata(memory_readdata));
    sdram_frontend_block_compare_pending #(.MAX_PENDING(16)) fallback_reader (
        .clk,.reset_n(mem_reset_n),.start(buildc_fb_start),.base_word(buildc_scan_base),
        .background_base_word(BACKGROUND_BASE_WORD),.word_count(25'(FRAME_WORDS)),
        .busy(buildc_f_busy),.done(buildc_f_done),.passed(buildc_f_passed),.failed(buildc_f_failed),
        .failure_code(),.failure_address(),.failure_expected(),.failure_actual(),
        .data_valid(buildc_f_valid),.data_ready(buildc_fb_ready),.data(buildc_f_data),.background_luma(buildc_f_background),
        .data_address(),.av_address(buildc_f_address),.av_read(buildc_f_read),
        .av_waitrequest(buildc_reader_wait[2]),.av_readdatavalid(buildc_reader_reply[2]),.av_readdata(memory_readdata));
    assign engine_passed=buildc_c_passed;
    assign engine_failed=buildc_c_failed || buildc_l_failed || buildc_f_failed;
    assign engine_data_valid=buildc_l_valid;assign engine_data=buildc_l_data;
    c4_capture_front #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT),.BACKGROUND_BASE(BACKGROUND_BASE_WORD),.DEADLINE_AWARE(1)) capture_front (
        .clk,.reset_n(mem_reset_n),.prepare(buildc_prepare),.epoch(frontend_background_crc),
        .capture_sof(writer_frame_start && buildc_capture_processing),.capture_eof(writer_frame_end && buildc_capture_processing),
        .capture_abort(buildc_capture_processing && (writer_frame_abort || adapter_error || frame_error)),
        .accept(buildc_accept && buildc_capture_processing),.pixel_offered(writer_pixel_valid && buildc_capture_processing),.rgb(writer_pixel_data),
        .writer_commit(frame_done && buildc_capture_processing),.writer_valid(frame_valid),.lanes_ready(buildc_lanes_ready && buildc_edge_ready),
        .fifo_level(buildc_fifo_level),.arm_ready(buildc_arm_ready),.pixel_ready(buildc_front_ready),
        .last_pixel(buildc_last),.background(buildc_background),.x(buildc_x),.y(buildc_y),
        .lane_start(buildc_lane_start),.stream_done(buildc_front_done),.failed(buildc_front_failed),
        .fault_code(buildc_front_fault),.fifo_highwater(buildc_fifo_highwater),.sample_count(buildc_samples),
        .true_shift(buildc_true_shift),.median_valid(buildc_median_valid),.median_done(buildc_median_done),
        .bg_address(buildc_bg_address),.bg_read(buildc_bg_read),.bg_busy(buildc_bg_busy),.bg_urgent(buildc_bg_urgent),
        .bg_waitrequest(buildc_reader_wait[0]),
        .bg_readdatavalid(buildc_reader_reply[0]),.bg_readdata(memory_readdata));

    c3_roi_lanes #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT)) speculative_lanes (
        .clk,.reset_n(mem_reset_n),.prepare(buildc_lane_start),.invalidate(buildc_predictor_invalidate),
        .source_error(buildc_front_failed || buildc_arb_failed || engine_failed || frame_error),
        .accept(buildc_accept && buildc_capture_processing),.last_pixel(buildc_last),.rgb(writer_pixel_data),
        .background(buildc_background),.x(buildc_x),.y(buildc_y),.stream_done(buildc_front_done),
        .true_shift(buildc_true_shift),.lanes_ready(buildc_lanes_ready),.result_valid(buildc_result_valid),
        .failed(buildc_lanes_failed),.result_record(buildc_record),.result_shift(buildc_result_shift),
        .hit(buildc_hit),.fallback(buildc_fallback),.prev_used_valid(buildc_prev_used),.selected_lane(buildc_selected_lane),
        .result_taken(buildc_result_taken),.fallback_start(buildc_fb_start),.fallback_busy(buildc_f_busy),
        .fallback_done(buildc_f_done),.fallback_passed(buildc_f_passed),.fallback_failed(buildc_f_failed),
        .fallback_data_valid(buildc_f_valid),.fallback_data(buildc_f_data),.fallback_background(buildc_f_background),
        .fallback_data_ready(buildc_fb_ready),.fallback_owns_core0(buildc_fb_owns));
    generate begin:parallel_snapshot
        wire [31:0] snapshot_capture_cycles, snapshot_frame_period_cycles;
        wire snapshot_timing_valid;
        if (1) begin:measure_timing
            camera_snapshot_timing timing_monitor (
                .clk, .reset_n(mem_reset_n && camera_config_done), .camera_vsync(cam_vsync),
                .writer_start(writer_frame_start), .writer_done(frame_done), .writer_valid(frame_valid),
                .capture_cycles(snapshot_capture_cycles), .frame_period_cycles(snapshot_frame_period_cycles),
                .timing_valid(snapshot_timing_valid)
            );
        end
        if (1) begin:stream_buffers
            c3_slot_controller buffers (
                .clk,.reset_n(mem_reset_n),.enabled(memory_test_passed && camera_config_done),
                .camera_settled(settled_frames==SETTLE_FRAMES),.mode_async({parallel_mode1,parallel_mode0}),
                .prepare(buildc_prepare),.arm_ready(buildc_arm_ready),.capture_processing(buildc_capture_processing),
                .calibrated(buildc_calibrated),.predictor_invalidate(buildc_predictor_invalidate),
                .scan_slot(stream_scan_slot),.offered_mode(buildc_offered_mode),
                .source_error(buildc_fifo_guard_failed || engine_failed || buildc_lanes_failed || buildc_edge_failed || buildc_bad_slot || buildc_front_failed || buildc_arb_failed || memory_test_failed || camera_config_error || capture_timeout || adapter_error || frame_error || link_read_error),
                .writer_done(frame_done),.writer_valid(frame_valid),.timing_valid(snapshot_timing_valid),
                .capture_cycles(snapshot_capture_cycles),.period_cycles(snapshot_frame_period_cycles),
                .packet_start(link_packet_start),.packet_done(link_packet_done),.selected_read_slot(link_selected_slot),
                .capture_request(stream_capture_command_raw),.write_slot(stream_write_slot),
                .frame_ready(stream_frame_ready),.offered_slot(stream_offered_slot),.offered_id(stream_id),
                .offered_capture_cycles(stream_capture_cycles),.offered_period_cycles(stream_period_cycles),
                .failed(stream_failed),.started(stream_started),.debug_state(stream_debug_state),
                .cal_busy(buildc_c_busy),.cal_done(buildc_c_done),.cal_passed(buildc_c_passed),.cal_failed(buildc_c_failed),
                .roi_valid(buildc_result_valid && buildc_edge_valid),.roi_record(buildc_selected_record),.roi_edge_changed(buildc_edge_changed),.roi_shift(buildc_result_shift),
                .roi_hit(buildc_hit),.roi_fallback(buildc_fallback),.roi_prev_valid(buildc_prev_used),
                .median_valid(buildc_median_valid),.median_done(buildc_median_done),.roi_lane(buildc_selected_lane),.fifo_highwater(buildc_capture_highwater),
                .fallback_owns_core0(buildc_fb_owns),
                .roi_taken(buildc_result_taken),.background_crc(frontend_background_crc),.cal_start(frontend_start),
                .calibrate(frontend_calibrate),.calibration_index(frontend_calibration_index),.roi_body(frontend_roi_body),.frame_age_cycles(buildc_frame_age_cycles));
        end

        wire link_clk_125, link_pll_locked, packet_reset_n, burst_queue_overflow;
        wire [7:0] packet_byte_data;
        wire packet_byte_valid, packet_byte_ready;
        assign link_clk_125=camera_link_clk;
        assign link_pll_locked=camera_link_pll_locked;
        parallel_camera_burst200_gap20 byte_link (
            .clk_50(clk), .link_clk(link_clk_125), .pll_locked(link_pll_locked),

            .reset_n(reset_n), .source_reset_n(packet_reset_n),
            .byte_data(packet_byte_data), .byte_valid(packet_byte_valid),
            .byte_ready(packet_byte_ready), .overflow_seen(burst_queue_overflow),
            .parallel_req, .parallel_data, .parallel_ack);

        c4_packet_bytes #(.IMG_WIDTH(IMG_WIDTH),.IMG_HEIGHT(IMG_HEIGHT)) pi_link (
            .clk, .reset_n(packet_reset_n),
            .frame_mode(buildc_offered_mode),
            .packet_start(link_packet_start), .packet_kind(),
            .byte_data(packet_byte_data), .byte_valid(packet_byte_valid),
            .byte_ready(packet_byte_ready),
            .fault_body(parallel_fault_body),
            .frame_ready(stream_frame_ready && memory_test_passed && !capture_failure), .source_error(memory_test_failed || camera_config_error || capture_failure || burst_queue_overflow),
            .frame_id(stream_id), .read_start(link_read_start), .read_offset(link_read_offset),
            .roi_body(frontend_roi_body),.frame_age_cycles(buildc_frame_age_cycles),.offered_slot(stream_offered_slot),
            .offered_base_word(buildc_offered_base),
            .selected_read_slot(link_selected_slot),.selected_base_word(link_base_word),.packet_done(link_packet_done),
            .timing_valid(stream_frame_ready),
            .capture_cycles(stream_capture_cycles),
            .frame_period_cycles(stream_period_cycles),
            .read_count(link_read_count), .read_rows(link_read_rows), .read_busy(buildc_l_busy), .read_done(buildc_l_done),
            .read_passed(buildc_l_passed), .read_failed(buildc_l_failed),
            .data_valid(engine_data_valid), .data(engine_data), .data_ready(link_data_ready),
            .read_error(link_read_error)
        );
    end endgenerate
    generate begin:stream_bus
        c4_sdram_scheduler arbiter (
            .clk,.reset_n(mem_reset_n),.hard_fault(stream_failed || buildc_front_failed || buildc_lanes_failed || buildc_fifo_guard_failed ||
                adapter_error || frame_error || capture_timeout || link_read_error || engine_failed),
            .c_exclusive(!memory_test_passed || frontend_calibrate),.b_active(buildc_bg_busy),
            .pixel_accept(buildc_accept),.writer_ending(ending_frame || aborting_frame || writer_done_pending),
            .pixel_permit(c4_pixel_permit),.writer_fenced(c4_writer_fenced),
            .reader_address({buildc_c_address,buildc_f_address,buildc_l_address,buildc_bg_address}),
            .reader_read({buildc_c_read,buildc_f_read,buildc_l_read,buildc_bg_read}),
            .c_write(buildc_c_write),.c_writedata(buildc_c_writedata),
            .reader_waitrequest(buildc_reader_wait),.reader_readdatavalid(buildc_reader_reply),
            .writer_address(av_address+(buildc_write_base-FRAME_BASE_WORD)),
            .writer_write(av_write),.writer_writedata(av_writedata),.writer_byteenable(av_byteenable),.writer_waitrequest,
            .reader_readdata(memory_readdata),.failed(buildc_arb_failed),
            .initialized(c4_mem_initialized),.writer_queued(c4_writer_queued),
            .sdram_clk,.sdram_cs_n,.sdram_cke,.sdram_ras_n,.sdram_cas_n,.sdram_we_n,
            .sdram_addr,.sdram_ba,.sdram_dqm,.sdram_dq);
    end endgenerate
    assign status_led_n = !mem_reset_n ? 1'b1 :
        diagnostic_code!=0 ? !error_pulse :
        !memory_test_passed ? status_count[22] :
        !camera_config_done ? status_count[23] :
        stream_started ? 1'b0 : status_count[25];

    always_ff @(posedge clk or negedge mem_reset_n)
        if (!mem_reset_n) begin
            capture_timer <= '0;
            capture_timeout <= 1'b0;
        end else if (capture_command) begin
            capture_timer <= '0;
        end else if (camera_config_done && (!frame_valid || capture_pending) && !capture_timeout) begin
            if (capture_timer == CAPTURE_TIMEOUT_CYCLES-1)
                capture_timeout <= 1'b1;
            else capture_timer <= capture_timer + 1'b1;
        end

    always_ff @(posedge clk or negedge mem_reset_n) begin
        if (!mem_reset_n)
            cam_xclk <= 1'b0;
        else
            cam_xclk <= ~cam_xclk;
    end
    c3_camera_config camera_config (
        .clk(clk),
        .reset_n(mem_reset_n && memory_test_passed),
        .camera_reset_n(cam_reset_n),
        .camera_pwdn(),
        .sccb_scl(cam_sioc),
        .sccb_sda(cam_siod),
        .config_busy(),
        .config_done(camera_config_done),
        .config_error(camera_config_error),
        .error_register(), .error_expected(), .error_actual()
    );
    wire camera_logic_clk=clk;
    wire camera_sample_enable;
    always_ff @(posedge camera_logic_clk or negedge reset_n) begin
        if (!reset_n)
            camera_ready_sync <= 2'b00;
        else
            camera_ready_sync <= {camera_ready_sync[0], camera_config_done && camera_pll_locked};
    end
    wire camera_input_vsync, camera_input_href;
    wire [7:0] camera_input_data;
    generate begin:camera_fast_input
        assign camera_pll_locked=camera_link_pll_locked;
        camera_fast_byte_bridge_200 bridge (
            .clk_50(clk), .sample_clk(camera_sample_clk),
            .board_reset_n(reset_n), .capture_reset_n(camera_capture_reset_n),
            .camera_pclk(cam_pclk), .camera_href(cam_href), .camera_vsync(cam_vsync),
            .camera_data(cam_data), .pll_locked(camera_link_pll_locked),
            .byte_valid(camera_sample_enable), .sampled_href(camera_input_href),
            .sampled_vsync(camera_input_vsync), .sampled_data(camera_input_data),
            .overflow_seen(camera_input_overflow));
    end endgenerate

    ov7670_capture_rgb565 #(
        .VSYNC_ACTIVE_LEVEL(1'b0),
        .FRAME_WIDTH(IMG_WIDTH),
        .FRAME_HEIGHT(IMG_HEIGHT),.USE_SAMPLE_ENABLE(1'b1)
    ) camera_capture (
        .pclk(camera_logic_clk),.sample_enable(camera_sample_enable),
        .reset_n(camera_capture_reset_n),
        .vsync(camera_input_vsync),
        .href(camera_input_href),
        .data(camera_input_data),
        .frame_start(camera_frame_start),
        .frame_end(camera_frame_end),
        .line_start(camera_line_start),
        .pixel_valid(camera_pixel_valid),
        .pixel_rgb565(camera_pixel_rgb565),
        .frame_error(camera_frame_error),.frame_error_flags(),
        .frame_byte_detail()
    );

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *)
    logic [1:0] capture_request_sync;
    logic capture_request_seen;
    always_ff @(posedge camera_logic_clk or negedge camera_capture_reset_n)
        if (!camera_capture_reset_n) capture_request_sync <= 0;
        else capture_request_sync <= {capture_request_sync[0],capture_request_toggle};

    always_ff @(posedge camera_logic_clk or negedge camera_capture_reset_n) begin
        if (!camera_capture_reset_n) begin
            settled_frames <= '0;
            capture_active <= 1'b0;
            capture_finished <= 1'b1;
            capture_request_seen <= 0;
        end else if (capture_request_sync[1]!=capture_request_seen) begin
            capture_request_seen <= capture_request_sync[1];
            capture_finished <= 0;
            capture_active <= 0;
        end else begin
            if (camera_frame_end && !capture_active && settled_frames < SETTLE_FRAMES)
                settled_frames <= settled_frames + 1'b1;
            if (camera_frame_start && !capture_finished && settled_frames == SETTLE_FRAMES)
                capture_active <= 1'b1;
            if (camera_frame_end && capture_active) begin
                capture_active <= 1'b0;
                capture_finished <= 1'b1;
            end
        end
    end

    buildc_pixel_adapter camera_to_memory_adapter (
        .async_reset_n(reset_n),
        .cam_clk(camera_logic_clk),
        .cam_frame_start(camera_frame_start && !capture_finished && settled_frames == SETTLE_FRAMES),
        .cam_frame_end(camera_frame_end && capture_active),
        .cam_frame_error(camera_frame_error || camera_input_overflow),
        .cam_pixel_valid(camera_pixel_valid && capture_active),
        .cam_pixel_data(camera_pixel_rgb565),
        .fifo_full(fifo_full),
        .fifo_overflow(fifo_overflow),
        .mem_clk(clk),
        .writer_frame_start(writer_frame_start),
        .writer_frame_end(writer_frame_end),
        .writer_frame_abort(writer_frame_abort),
        .writer_pixel_valid(writer_pixel_valid),
        .writer_pixel_data(writer_pixel_data),
        .writer_pixel_ready(writer_pixel_ready),
        .writer_busy(busy),
        .writer_frame_error(frame_error),
        .adapter_error(adapter_internal_error), .overflow_seen(overflow_seen), .fifo_level(buildc_fifo_level)
    );

    avalon_rgb565_frame_writer #(
        .IMG_WIDTH(IMG_WIDTH),
        .IMG_HEIGHT(IMG_HEIGHT),
        .ADDR_BITS(24),
        .FRAME_BASE_WORD(FRAME_BASE_WORD)
    ) frame_writer (
        .clk(clk),
        .reset_n(mem_reset_n),
        .frame_start(writer_frame_start),
        .frame_end(writer_frame_end),
        .frame_abort(writer_frame_abort),
        .pixel_valid(writer_pixel_valid && c4_pixel_permit && (!buildc_capture_processing || buildc_front_ready)),
        .pixel_data(writer_pixel_data),
        .pixel_ready(buildc_rgb_ready),
        .busy(busy),
        .frame_done(frame_done_queued),
        .frame_valid(frame_valid),
        .frame_error(frame_error),
        .av_address(av_address),
        .av_write(av_write),
        .av_byteenable(av_byteenable),
        .av_writedata(av_writedata),
        .av_waitrequest(writer_waitrequest),
        .received_pixels(received_pixels), .committed_pixels(committed_pixels),
        .pending_write(pending_write), .ending_frame(ending_frame), .aborting_frame(aborting_frame)
    );
    always_ff @(posedge clk or negedge mem_reset_n) begin
        if(!mem_reset_n) begin capture_pending<=0;capture_request_toggle<=0;end
        else begin
            if(frame_done && frame_valid && !capture_failure) capture_pending<=0;
            if(stream_capture_command) begin capture_pending<=1;capture_request_toggle<=~capture_request_toggle;end
        end
    end
    generate begin:parallel_fault_diagnostics
        logic latched;
        logic [31:0] starts, ends, requests;
        logic [447:0] body;
        wire [31:0] flags={16'd0,capture_pending,camera_config_error,memory_test_failed,
            aborting_frame,ending_frame,pending_write,frame_valid,busy,link_read_error,
            engine_failed,writer_frame_abort,stream_failed,overflow_seen,frame_error,
            adapter_error,capture_timeout};
        always_ff @(posedge clk or negedge mem_reset_n) begin
            if (!mem_reset_n) begin latched<=0; starts<=0; ends<=0; requests<=0; body<=0; end
            else begin
                if (writer_frame_start) starts<=starts+1'b1;
                if (writer_frame_end) ends<=ends+1'b1;
                if (stream_capture_command) requests<=requests+1'b1;
                if (!latched && (capture_failure || link_read_error || engine_failed ||
                                 memory_test_failed || camera_config_error)) begin
                    latched<=1;
                    body<={flags,received_pixels,committed_pixels,32'(FRAME_WORDS),
                        32'(capture_timer),starts+32'(writer_frame_start),
                        ends+32'(writer_frame_end),requests+32'(stream_capture_command),
                        stream_debug_state,stream_id,
                        31'd0,parallel_snapshot.snapshot_timing_valid,
                        parallel_snapshot.snapshot_capture_cycles,
                        parallel_snapshot.snapshot_frame_period_cycles,32'd0};
                end
            end
        end
        assign parallel_fault_body=body;
    end endgenerate

endmodule
