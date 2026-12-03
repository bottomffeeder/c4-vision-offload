

module c3_camera_config #(
    parameter integer CLK_HZ=50_000_000, SCCB_HZ=100_000,
    parameter integer STARTUP_DELAY_CLKS=500_000,
    parameter integer SENSOR_RESET_DELAY_CLKS=250_000,
    parameter logic [7:0] EXPECTED_VERSION=8'h73
) (
    input logic clk, reset_n,
    output logic camera_reset_n,
    output wire camera_pwdn,
    output wire sccb_scl,
    inout wire sccb_sda,
    output logic config_busy, config_done, config_error,
    output logic [7:0] error_register, error_expected, error_actual
);
    localparam integer AUTOMATIC_SETTLE_CLKS=150_000_000;
    localparam logic [7:0] CLOCK_DIVIDER=8'h40;

    localparam integer QUARTER_PERIOD_CLKS=(CLK_HZ+4*SCCB_HZ-1)/(4*SCCB_HZ);
    localparam integer RESET_MAX_DELAY=(STARTUP_DELAY_CLKS>SENSOR_RESET_DELAY_CLKS)?
                                 STARTUP_DELAY_CLKS:SENSOR_RESET_DELAY_CLKS;
    localparam integer MAX_DELAY=(AUTOMATIC_SETTLE_CLKS>RESET_MAX_DELAY)?
                                 AUTOMATIC_SETTLE_CLKS:RESET_MAX_DELAY;
    localparam integer TIMER_LIMIT=(QUARTER_PERIOD_CLKS>MAX_DELAY)?
                                   QUARTER_PERIOD_CLKS:MAX_DELAY;
    localparam integer TIMER_BITS=(TIMER_LIMIT<2)?1:$clog2(TIMER_LIMIT+1);
    localparam integer CONFIG_COUNT=32;

    localparam integer CONFIG_INDEX_BITS=$clog2(CONFIG_COUNT+1);
    localparam integer BASE_VERIFY_COUNT=8, VERIFY_COUNT=9;
    typedef enum logic [3:0] {
        POWER_WAIT, RESET_WAIT, SOFTWARE_RESET_WAIT, IDLE, START,
        BIT_LOW, BIT_RISE, BIT_HIGH, BIT_FALL,
        STOP_LOW, STOP_HIGH, STOP_RELEASE, FINISHED, AUTOMATIC_SETTLE
    } state_t;
    typedef enum logic [1:0] {WRITE_CONFIG, READ_SELECT, READ_DATA, WRITE_FREEZE} operation_t;
    state_t state;
    operation_t operation;
    logic [TIMER_BITS-1:0] timer_count;
    logic [CONFIG_INDEX_BITS-1:0] config_index;
    logic [4:0] bit_index;
    logic [3:0] verify_index;
    logic [7:0] read_byte;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *)
    logic [1:0] sda_sync;
    logic sda_drive_low, scl_release;
    logic [15:0] register_word;
    logic [26:0] packet_bits;
    logic [23:0] verification_word;
    wire [7:0] verify_register=verification_word[23:16];
    wire [7:0] verify_expected=verification_word[15:8];
    wire [7:0] verify_mask=verification_word[7:0];
    wire [4:0] final_bit=(operation==WRITE_CONFIG || operation==WRITE_FREEZE)?5'd26:5'd17;
    logic timer_tick;
    assign sccb_sda=sda_drive_low?1'b0:1'bz;
    assign sccb_scl=scl_release?1'bz:1'b0;
    assign camera_pwdn=1'b0;
    initial begin
        if(CLK_HZ<1 || SCCB_HZ<1 || CLK_HZ<4*SCCB_HZ ||
           STARTUP_DELAY_CLKS<1 || SENSOR_RESET_DELAY_CLKS<1)
            $fatal(1,"Invalid SCCB clock/delay parameters");
    end

    function automatic logic [15:0] config_word(input logic [CONFIG_INDEX_BITS-1:0] index);
        case(index)
            0: config_word=16'h1280;
            1: config_word={8'h11,CLOCK_DIVIDER};
            2: config_word=16'h3A04;
            3: config_word=16'h1200;
            4: config_word=16'h1713;
            5: config_word=16'h1801;
            6: config_word=16'h32B6;
            7: config_word=16'h1902;
            8: config_word=16'h1A7A;
            9: config_word=16'h030A;
            10: config_word=16'h0C00;
            11: config_word=16'h3E00;
            12: config_word=16'h703A;

            13: config_word=16'h7135;
            14: config_word=16'h7211;
            15: config_word=16'h73F0;
            16: config_word=16'hA202;
            17: config_word=16'h1502;
            18: config_word=16'h1204;
            19: config_word=16'h8C00;
            20: config_word=16'h0400;
            21: config_word=16'h40D0;
            22: config_word=16'h1438;
            23: config_word=16'h4FB3;
            24: config_word=16'h50B3;
            25: config_word=16'h5100;
            26: config_word=16'h523D;
            27: config_word=16'h53A7;
            28: config_word=16'h54E4;
            29: config_word=16'h3DC0;
            30: config_word=16'h13E7;
            31: config_word=16'hB084;
            default: config_word=16'h0000;
        endcase
    endfunction

    function automatic logic [23:0] verify_word(input logic [3:0] index);
        if(index==BASE_VERIFY_COUNT)
            return 24'h13E007;
        case(index)
            0: verify_word=24'h0A76FF;
            1: verify_word={8'h0B,EXPECTED_VERSION,8'hFF};
            2: verify_word=24'h1204BF;
            3: verify_word=24'h15027F;
            4: verify_word=24'h40D0F0;
            5: verify_word={8'h11,CLOCK_DIVIDER,8'h7F};
            6: verify_word=24'h8C0003;
            7: verify_word=24'hB084FF;
            default: verify_word='0;
        endcase
    endfunction

    always_ff @(posedge clk or negedge reset_n)
        if(!reset_n) sda_sync<=2'b11;
        else sda_sync<={sda_sync[0],sccb_sda};

    always_comb begin
        register_word=config_word(config_index);
        verification_word=verify_word(verify_index);
        case(operation)
            WRITE_CONFIG: packet_bits={8'h42,1'b1,register_word[15:8],1'b1,register_word[7:0],1'b1};
            WRITE_FREEZE: packet_bits={8'h42,1'b1,8'h13,1'b1,8'hE0,1'b1};
            READ_SELECT: packet_bits={8'h42,1'b1,verify_register,1'b1,9'h1FF};
            default: packet_bits={8'h43,1'b1,8'hFF,1'b1,9'h1FF};
        endcase
        if(state==POWER_WAIT || state==RESET_WAIT)
            timer_tick=(timer_count==STARTUP_DELAY_CLKS-1);
        else if(state==SOFTWARE_RESET_WAIT)
            timer_tick=(timer_count==SENSOR_RESET_DELAY_CLKS-1);
        else if(state==AUTOMATIC_SETTLE)
            timer_tick=(timer_count==AUTOMATIC_SETTLE_CLKS-1);
        else
            timer_tick=(timer_count==QUARTER_PERIOD_CLKS-1);
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if(!reset_n) begin
            state<=POWER_WAIT; timer_count<='0; config_index<='0; bit_index<='0;
            camera_reset_n<=1'b0; scl_release<=1'b1; sda_drive_low<=1'b0;
            config_busy<=1'b1; config_done<=1'b0;
            config_error<=1'b0; error_register<='0; error_expected<='0; error_actual<='0;
            operation<=WRITE_CONFIG; verify_index<='0; read_byte<='0;
        end else if(state!=FINISHED) begin
            if(timer_tick) timer_count<='0;
            else timer_count<=timer_count+1'b1;
            if(timer_tick) case(state)
                POWER_WAIT: begin camera_reset_n<=1'b1; state<=RESET_WAIT; end
                RESET_WAIT, SOFTWARE_RESET_WAIT: state<=IDLE;
                IDLE: begin
                    if(operation==WRITE_CONFIG && config_index==CONFIG_COUNT) begin
                        begin
                            timer_count<='0;
                            state<=AUTOMATIC_SETTLE;
                        end
                    end else begin
                        scl_release<=1'b1; sda_drive_low<=1'b1; state<=START;
                    end
                end
                AUTOMATIC_SETTLE: begin operation<=WRITE_FREEZE; state<=IDLE; end
                START: begin scl_release<=1'b0; bit_index<=0; state<=BIT_LOW; end
                BIT_LOW: begin
                    scl_release<=1'b0;
                    sda_drive_low<=~packet_bits[26-bit_index];
                    state<=BIT_RISE;
                end
                BIT_RISE: begin scl_release<=1'b1; state<=BIT_HIGH; end
                BIT_HIGH: state<=BIT_FALL;
                BIT_FALL: begin
                    if(operation==READ_DATA && bit_index>=9 && bit_index<=16)
                        read_byte<={read_byte[6:0],sda_sync[1]};
                    scl_release<=1'b0;
                    if(bit_index==final_bit) state<=STOP_LOW;
                    else begin bit_index<=bit_index+1'b1; state<=BIT_LOW; end
                end
                STOP_LOW: begin scl_release<=1'b0; sda_drive_low<=1'b1; state<=STOP_HIGH; end
                STOP_HIGH: begin scl_release<=1'b1; state<=STOP_RELEASE; end
                STOP_RELEASE: begin
                    sda_drive_low<=1'b0;
                    state<=IDLE;
                    case(operation)
                        WRITE_CONFIG: begin
                            config_index<=config_index+1'b1;
                            if(config_index==0) state<=SOFTWARE_RESET_WAIT;
                        end
                        WRITE_FREEZE: operation<=READ_SELECT;
                        READ_SELECT: begin operation<=READ_DATA; read_byte<='0; end
                        READ_DATA: begin
                            if((read_byte & verify_mask)==(verify_expected & verify_mask)) begin
                                if(verify_index==VERIFY_COUNT-1) begin
                                    config_done<=1'b1; config_busy<=1'b0; state<=FINISHED;
                                end else begin
                                    verify_index<=verify_index+1'b1; operation<=READ_SELECT;
                                end
                            end else begin
                                config_error<=1'b1; config_busy<=1'b0; state<=FINISHED;
                                error_register<=verify_register;
                                error_expected<=verify_expected; error_actual<=read_byte;
                            end
                        end
                        default: begin config_error<=1'b1; config_busy<=1'b0; state<=FINISHED; end
                    endcase
                end
                default: begin
                    state<=POWER_WAIT; camera_reset_n<=1'b0;
                    scl_release<=1'b1; sda_drive_low<=1'b0;
                    config_index<='0; bit_index<='0;
                    config_done<=1'b0; config_error<=1'b1;
                    config_busy<=1'b0; state<=FINISHED;
                end
            endcase
        end
    end
endmodule
