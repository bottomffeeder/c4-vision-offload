

module sdram_memory_engine_frontend #(
    parameter integer ADDR_BITS = 24,
    parameter integer WATCHDOG_CYCLES = 50000000
) (
    input logic clk, reset_n, start, self_test,

    input logic calibrate, compare_background,
    input wire [1:0] calibration_index,
    output logic [31:0] background_crc,
    input logic [ADDR_BITS-1:0] background_base_word,
    output logic [7:0] background_luma,
    input logic [ADDR_BITS-1:0] base_word,
    input logic [ADDR_BITS:0] word_count,
    output wire busy,
    output logic done, passed, failed,
    output logic [1:0] failure_code,
    output logic [ADDR_BITS-1:0] failure_address,
    output logic [15:0] failure_expected, failure_actual,
    output wire data_valid,
    input logic data_ready,
    output logic [15:0] data,
    output wire [ADDR_BITS-1:0] data_address,
    output wire [ADDR_BITS-1:0] av_address,
    output wire av_read, av_write,
    output wire [15:0] av_writedata,
    input logic av_waitrequest, av_readdatavalid,
    input logic [15:0] av_readdata
);
    localparam integer WATCHDOG_BITS = (WATCHDOG_CYCLES < 2) ? 1 : $clog2(WATCHDOG_CYCLES);
    typedef enum logic [2:0] {IDLE, WRITE_WORD, READ_WORD, WAIT_REPLY, HOLD_DATA, FAULT, WRITE_BACKGROUND} state_t;
    state_t state;
    import pixel_math_pkg::rgb565_luma;
    logic test_latched, calibrate_latched, compare_latched, background_phase;
    logic [1:0] member_index;
    logic [15:0] background_word;
    logic [31:0] calibration_crc;
    wire [10:0] luma_sum={1'b0,av_readdata[9:0]} + {3'b000,rgb565_luma(data)};
    function automatic [31:0] crc_byte(input [31:0] prior,input [7:0] value);
        reg [31:0] c;
        begin
            c=prior ^ {24'd0,value};
            for(integer b=0;b<8;b=b+1) c=(c>>1) ^ (c[0] ? 32'hedb88320 : 0);
            crc_byte=c;
        end
    endfunction
    logic [ADDR_BITS-1:0] background_base_latched;
    logic [ADDR_BITS-1:0] base_latched, index;
    logic [ADDR_BITS:0] count_latched;
    logic [1:0] pattern;
    logic [WATCHDOG_BITS-1:0] watchdog;
    wire last_word = ({1'b0, index} + 1'b1 == count_latched);
    wire write_fire = av_write && !av_waitrequest;
    wire read_fire = av_read && !av_waitrequest;
    wire reply_fire = av_readdatavalid && (state == WAIT_REPLY || read_fire);
    wire watching = state == WRITE_WORD || state == WRITE_BACKGROUND || state == READ_WORD || state == WAIT_REPLY;
    wire progress = write_fire || read_fire || reply_fire;
    wire [15:0] expected = test_pattern(av_address, pattern);

    function automatic logic [15:0] test_pattern(
        input logic [ADDR_BITS-1:0] address, input logic [1:0] selection
    );
        logic [15:0] low_word, high_word;
        low_word = 16'(address);
        high_word = 16'(address >> 16);
        case (selection)
            0: test_pattern = low_word;
            1: test_pattern = ~low_word;
            2: test_pattern = high_word ^ 16'h5aa5;
            3: test_pattern = ~(high_word ^ 16'h5aa5);
        endcase
    endfunction

    assign busy = state != IDLE;
    assign av_address = ((state == WRITE_BACKGROUND || background_phase) ?
                         background_base_latched : base_latched) + index;
    assign av_read = state == READ_WORD;
    assign av_write = state == WRITE_WORD || state == WRITE_BACKGROUND;
    assign av_writedata = (state == WRITE_BACKGROUND) ?
                          background_word : expected;
    assign data_address = base_latched + index;
    assign data_valid = state == HOLD_DATA && !test_latched && !failed;

    initial begin
        if (ADDR_BITS < 1 || ADDR_BITS > 32 || WATCHDOG_CYCLES < 1)
            $fatal(1, "Invalid memory-engine parameters");
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state <= IDLE;
            test_latched <= 1'b0;
            calibrate_latched <= 0; compare_latched <= 0; background_phase <= 0;
            background_base_latched <= '0; background_luma <= '0;
            member_index<=0;background_word<=0;calibration_crc<=32'hffffffff;background_crc<=0;
            base_latched <= '0;
            index <= '0;
            count_latched <= '0;
            pattern <= '0;
            watchdog <= '0;
            done <= 1'b0;
            passed <= 1'b0;
            failed <= 1'b0;
            failure_code <= '0;
            failure_address <= '0;
            failure_expected <= '0;
            failure_actual <= '0;
            data <= '0;
        end else begin
            done <= 1'b0;
            if (!watching || progress) watchdog <= '0;
            else if (!failed) watchdog <= watchdog + 1'b1;

            if (failed && state != IDLE) begin

                if (((state == WRITE_WORD || state == WRITE_BACKGROUND) && write_fire) ||
                    (state == READ_WORD && read_fire))
                    state <= FAULT;
            end else if (watching && !progress && watchdog == WATCHDOG_CYCLES - 1) begin
                failed <= 1'b1;
                done <= 1'b1;
                failure_code <= 2'd3;
                failure_address <= av_address;
                failure_expected <= (state==WRITE_BACKGROUND) ? av_writedata : expected;
                failure_actual <= '0;
                if (state == WAIT_REPLY) state <= FAULT;
            end else begin
                case (state)
                    IDLE: if (start) begin
                        passed <= 1'b0;
                        failed <= 1'b0;
                        failure_code <= '0;
                        failure_address <= '0;
                        failure_expected <= '0;
                        failure_actual <= '0;
                        base_latched <= base_word;
                        count_latched <= word_count;
                        test_latched <= self_test;
                        calibrate_latched <= calibrate;
                        member_index<=calibration_index;
                        calibration_crc<=32'hffffffff;background_crc<=0;
                        compare_latched <= compare_background;
                        background_base_latched <= background_base_word;
                        background_phase <= 0;
                        pattern <= '0;
                        index <= '0;
                        if (word_count == 0 ||
                            64'(base_word) + 64'(word_count) > (64'd1 << ADDR_BITS) ||
                            ((calibrate || compare_background) &&
                             (self_test || (calibrate && compare_background) ||
                              64'(background_base_word)+64'(word_count) > (64'd1 << ADDR_BITS) ||
                              !(64'(base_word)+64'(word_count) <= 64'(background_base_word) ||
                                64'(background_base_word)+64'(word_count) <= 64'(base_word))))) begin
                            failed <= 1'b1;
                            done <= 1'b1;
                            failure_code <= 2'd1;
                        end else state <= self_test ? WRITE_WORD : READ_WORD;
                    end
                    WRITE_WORD: if (write_fire) begin
                        if (last_word) begin
                            index <= '0;
                            state <= READ_WORD;
                        end else index <= index + 1'b1;
                    end
                    READ_WORD: if (read_fire) begin

                        if (av_readdatavalid) begin
                            if (background_phase) begin
                                background_phase<=0;
                                if(calibrate_latched) begin
                                    background_word<=member_index==3 ? 16'((luma_sum+11'd2)>>2) : 16'(luma_sum);
                                    state<=WRITE_BACKGROUND;
                                end else begin
                                    background_luma<=av_readdata[7:0];state<=HOLD_DATA;
                                end
                            end else begin
                                data <= av_readdata;
                                if (calibrate_latched) begin
                                    if(member_index==0) begin
                                        background_word<={8'd0,rgb565_luma(av_readdata)};state<=WRITE_BACKGROUND;
                                    end else begin background_phase<=1;state<=READ_WORD;end
                                end
                                else if (compare_latched) begin background_phase <= 1; state <= READ_WORD; end
                                else state <= HOLD_DATA;
                            end
                        end else state <= WAIT_REPLY;
                    end
                    WAIT_REPLY: if (av_readdatavalid) begin
                        if (background_phase) begin
                            background_phase<=0;
                            if(calibrate_latched) begin
                                background_word<=member_index==3 ? 16'((luma_sum+11'd2)>>2) : 16'(luma_sum);
                                state<=WRITE_BACKGROUND;
                            end else begin
                                background_luma<=av_readdata[7:0];state<=HOLD_DATA;
                            end
                        end else begin
                            data <= av_readdata;
                            if (calibrate_latched) begin
                                    if(member_index==0) begin
                                        background_word<={8'd0,rgb565_luma(av_readdata)};state<=WRITE_BACKGROUND;
                                    end else begin background_phase<=1;state<=READ_WORD;end
                                end
                            else if (compare_latched) begin background_phase <= 1; state <= READ_WORD; end
                            else state <= HOLD_DATA;
                        end
                    end
                    WRITE_BACKGROUND: if (write_fire) begin
                        if(member_index==3) begin
                            calibration_crc<=crc_byte(calibration_crc,background_word[7:0]);
                            if(last_word) background_crc<=~crc_byte(calibration_crc,background_word[7:0]);
                        end
                        if (last_word) begin passed <= 1; done <= 1; state <= IDLE; end
                        else begin index <= index+1'b1; state <= READ_WORD; end
                    end
                    HOLD_DATA: if (test_latched || data_ready) begin
                        if (test_latched && data != expected) begin
                            failed <= 1'b1;
                            done <= 1'b1;
                            failure_code <= 2'd2;
                            failure_address <= av_address;
                            failure_expected <= expected;
                            failure_actual <= data;
                            state <= IDLE;
                        end else if (last_word) begin
                            if (test_latched && pattern != 3) begin
                                pattern <= pattern + 1'b1;
                                index <= '0;
                                state <= WRITE_WORD;
                            end else begin
                                passed <= 1'b1;
                                done <= 1'b1;
                                state <= IDLE;
                            end
                        end else begin
                            index <= index + 1'b1;
                            state <= READ_WORD;
                        end
                    end
                    default: state <= FAULT;
                endcase
            end
        end
    end
endmodule
