

module async_fifo_gray_fast #(
    parameter integer DATA_WIDTH = 17,
    parameter integer ADDR_WIDTH = 10,
    parameter bit WR_GRAY_HALF_CYCLE = 0,
    parameter bit RD_GRAY_HALF_CYCLE = 0
) (
    input  logic                  async_reset_n,

    input  logic                  wr_clk,
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic                  full,
    output logic                  wr_overflow,

    input  logic                  rd_clk,
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic                  rd_valid,
    output logic                  empty
);

    localparam integer PTR_WIDTH = ADDR_WIDTH + 1;
    localparam integer DEPTH = 1 << ADDR_WIDTH;

    initial begin
        if (DATA_WIDTH < 1 || ADDR_WIDTH < 2 || ADDR_WIDTH > 20)
            $fatal(1, "FIFO needs positive data width and address width 2..20");
    end

    logic [DATA_WIDTH-1:0] memory [0:DEPTH-1];

    logic [PTR_WIDTH-1:0] wr_bin;

    // Quartus can merge the identical binary/Gray MSB and a name-based bus

    (* preserve *) logic [PTR_WIDTH-1:0] wr_gray;
    logic [PTR_WIDTH-1:0] rd_bin;
    (* preserve *) logic [PTR_WIDTH-1:0] rd_gray;

    // Quartus identifies and preserves the two stages of each CDC pointer

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *) logic [PTR_WIDTH-1:0] rd_gray_wr_sync1;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *) logic [PTR_WIDTH-1:0] rd_gray_wr_sync2;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *) logic [PTR_WIDTH-1:0] wr_gray_rd_sync1;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION \"FORCED IF ASYNCHRONOUS\"", preserve *) logic [PTR_WIDTH-1:0] wr_gray_rd_sync2;

    logic [1:0] wr_reset_pipe;
    logic [1:0] rd_reset_pipe;
    wire wr_reset_n = wr_reset_pipe[1];
    wire rd_reset_n = rd_reset_pipe[1];

    (* preserve *) logic [PTR_WIDTH-1:0] wr_gray_advertised;
    (* preserve *) logic [PTR_WIDTH-1:0] rd_gray_advertised;
    generate
        if (WR_GRAY_HALF_CYCLE) begin : advertise_write_half
            always_ff @(negedge wr_clk or negedge wr_reset_n) begin
                if (!wr_reset_n) wr_gray_advertised <= '0;
                else wr_gray_advertised <= wr_gray;
            end
        end else begin : advertise_write_direct
            assign wr_gray_advertised = wr_gray;
        end
        if (RD_GRAY_HALF_CYCLE) begin : advertise_read_half
            always_ff @(negedge rd_clk or negedge rd_reset_n) begin
                if (!rd_reset_n) rd_gray_advertised <= '0;
                else rd_gray_advertised <= rd_gray;
            end
        end else begin : advertise_read_direct
            assign rd_gray_advertised = rd_gray;
        end
    endgenerate

    logic [PTR_WIDTH-1:0] wr_bin_next;
    logic [PTR_WIDTH-1:0] wr_gray_next;
    logic [PTR_WIDTH-1:0] rd_bin_next;
    logic [PTR_WIDTH-1:0] rd_gray_next;
    logic full_next;
    logic empty_next;
    logic wr_fire;
    logic rd_fire;

    always_ff @(posedge wr_clk or negedge async_reset_n) begin
        if (!async_reset_n)
            wr_reset_pipe <= 2'b00;
        else
            wr_reset_pipe <= {wr_reset_pipe[0], 1'b1};
    end

    always_ff @(posedge rd_clk or negedge async_reset_n) begin
        if (!async_reset_n)
            rd_reset_pipe <= 2'b00;
        else
            rd_reset_pipe <= {rd_reset_pipe[0], 1'b1};
    end

    wire [PTR_WIDTH-1:0] wr_increment=wr_bin+1'b1;
    wire [PTR_WIDTH-1:0] rd_increment=rd_bin+1'b1;
    wire [PTR_WIDTH-1:0] wr_increment_gray=(wr_increment>>1)^wr_increment;
    wire [PTR_WIDTH-1:0] rd_increment_gray=(rd_increment>>1)^rd_increment;
    wire [PTR_WIDTH-1:0] full_compare={~rd_gray_wr_sync2[PTR_WIDTH-1:PTR_WIDTH-2],rd_gray_wr_sync2[PTR_WIDTH-3:0]};
    always_comb begin
        wr_fire = wr_en && !full;
        rd_fire = rd_en && !empty;

        wr_bin_next = wr_fire ? wr_increment : wr_bin;
        wr_gray_next = wr_fire ? wr_increment_gray : wr_gray;

        rd_bin_next = rd_fire ? rd_increment : rd_bin;
        rd_gray_next = rd_fire ? rd_increment_gray : rd_gray;

        full_next = wr_fire ? wr_increment_gray==full_compare : wr_gray==full_compare;
        empty_next = rd_fire ? rd_increment_gray==wr_gray_rd_sync2 : rd_gray==wr_gray_rd_sync2;
    end

    always_ff @(posedge wr_clk or negedge wr_reset_n) begin
        if (!wr_reset_n) begin
            rd_gray_wr_sync1 <= '0;
            rd_gray_wr_sync2 <= '0;
        end else begin
            rd_gray_wr_sync1 <= rd_gray_advertised;
            rd_gray_wr_sync2 <= rd_gray_wr_sync1;
        end
    end

    always_ff @(posedge rd_clk or negedge rd_reset_n) begin
        if (!rd_reset_n) begin
            wr_gray_rd_sync1 <= '0;
            wr_gray_rd_sync2 <= '0;
        end else begin
            wr_gray_rd_sync1 <= wr_gray_advertised;
            wr_gray_rd_sync2 <= wr_gray_rd_sync1;
        end
    end

    always_ff @(posedge wr_clk or negedge wr_reset_n) begin
        if (!wr_reset_n) begin
            wr_bin      <= '0;
            wr_gray     <= '0;
            full        <= 1'b0;
            wr_overflow <= 1'b0;
        end else begin
            if (wr_fire)
                memory[wr_bin[ADDR_WIDTH-1:0]] <= wr_data;

            wr_bin  <= wr_bin_next;
            wr_gray <= wr_gray_next;
            full    <= full_next;

            if (wr_en && full)
                wr_overflow <= 1'b1;
        end
    end

    always_ff @(posedge rd_clk or negedge rd_reset_n) begin
        if (!rd_reset_n) begin
            rd_bin   <= '0;
            rd_gray  <= '0;
            rd_data  <= '0;
            rd_valid <= 1'b0;
            empty    <= 1'b1;
        end else begin
            rd_valid <= rd_fire;
            if (rd_fire)
                rd_data <= memory[rd_bin[ADDR_WIDTH-1:0]];

            rd_bin  <= rd_bin_next;
            rd_gray <= rd_gray_next;
            empty   <= empty_next;
        end
    end

endmodule
