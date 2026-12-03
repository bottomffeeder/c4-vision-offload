

module buildc_async_fifo_gray #(
    parameter integer DATA_WIDTH = 17,
    parameter integer ADDR_WIDTH = 10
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
    output logic                  empty,
    output wire [ADDR_WIDTH:0]     rd_occupancy
);

    function automatic [ADDR_WIDTH:0] gray_to_binary(input [ADDR_WIDTH:0] gray);
        integer i;
        begin
            gray_to_binary[ADDR_WIDTH]=gray[ADDR_WIDTH];
            for(i=ADDR_WIDTH-1;i>=0;i=i-1)
                gray_to_binary[i]=gray_to_binary[i+1]^gray[i];
        end
    endfunction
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

    assign rd_occupancy=gray_to_binary(wr_gray_rd_sync2)-rd_bin;

    logic [1:0] wr_reset_pipe;
    logic [1:0] rd_reset_pipe;
    wire wr_reset_n = wr_reset_pipe[1];
    wire rd_reset_n = rd_reset_pipe[1];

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

    always_comb begin
        wr_fire = wr_en && !full;
        rd_fire = rd_en && !empty;

        wr_bin_next = wr_bin + wr_fire;
        wr_gray_next = (wr_bin_next >> 1) ^ wr_bin_next;

        rd_bin_next = rd_bin + rd_fire;
        rd_gray_next = (rd_bin_next >> 1) ^ rd_bin_next;

        full_next = (wr_gray_next == {
            ~rd_gray_wr_sync2[PTR_WIDTH-1:PTR_WIDTH-2],
             rd_gray_wr_sync2[PTR_WIDTH-3:0]
        });

        empty_next = (rd_gray_next == wr_gray_rd_sync2);
    end

    always_ff @(posedge wr_clk or negedge wr_reset_n) begin
        if (!wr_reset_n) begin
            rd_gray_wr_sync1 <= '0;
            rd_gray_wr_sync2 <= '0;
        end else begin
            rd_gray_wr_sync1 <= rd_gray;
            rd_gray_wr_sync2 <= rd_gray_wr_sync1;
        end
    end

    always_ff @(posedge rd_clk or negedge rd_reset_n) begin
        if (!rd_reset_n) begin
            wr_gray_rd_sync1 <= '0;
            wr_gray_rd_sync2 <= '0;
        end else begin
            wr_gray_rd_sync1 <= wr_gray;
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
