

module binary_morph3x3 #(
    parameter integer IMG_WIDTH = 640,
    parameter integer X_BITS = 10,
    parameter integer Y_BITS = 9,
    parameter logic OP_ERODE = 1'b1
) (
    input  logic              clk,
    input  logic              reset_n,
    input  logic              pixel_valid,
    input  logic              mask_in,
    input  logic [X_BITS-1:0] x,
    input  logic [Y_BITS-1:0] y,
    output logic              valid_out,
    output logic              mask_out,
    output logic [X_BITS-1:0] x_out,
    output logic [Y_BITS-1:0] y_out
);

    logic [IMG_WIDTH-1:0] row_delay1;
    logic [IMG_WIDTH-1:0] row_delay2;

    logic top_h1, top_h2;
    logic mid_h1, mid_h2;
    logic bot_h1, bot_h2;
    logic top_now, mid_now;
    logic [8:0] window_bits;
    logic morph_value;

    initial begin
        if (IMG_WIDTH < 3 || X_BITS < 1 || Y_BITS < 1 ||
            64'(IMG_WIDTH) > (64'd1 << X_BITS))
            $fatal(1, "Invalid 3x3 morphology geometry");
    end

    always_ff @(posedge clk) begin
        if (reset_n && pixel_valid) begin
            row_delay2 <= {row_delay2[IMG_WIDTH-2:0], mid_now};
            row_delay1 <= {row_delay1[IMG_WIDTH-2:0], mask_in};
        end
    end

    always_comb begin
        top_now = row_delay2[IMG_WIDTH-1];
        mid_now = row_delay1[IMG_WIDTH-1];

        window_bits = {
            top_h2, top_h1, top_now,
            mid_h2, mid_h1, mid_now,
            bot_h2, bot_h1, mask_in
        };

        if (OP_ERODE)
            morph_value = &window_bits;
        else
            morph_value = |window_bits;
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            top_h1 <= 1'b0;
            top_h2 <= 1'b0;
            mid_h1 <= 1'b0;
            mid_h2 <= 1'b0;
            bot_h1 <= 1'b0;
            bot_h2 <= 1'b0;
            valid_out <= 1'b0;
            mask_out <= 1'b0;
            x_out <= {X_BITS{1'b0}};
            y_out <= {Y_BITS{1'b0}};
        end else begin
            valid_out <= pixel_valid;
            if (pixel_valid) begin
                x_out <= x;
                y_out <= y;
                if ((x >= 2) && (y >= 2))
                    mask_out <= morph_value;
                else
                    mask_out <= 1'b0;

                if (x == 0) begin
                    top_h1 <= top_now;
                    top_h2 <= 1'b0;
                    mid_h1 <= mid_now;
                    mid_h2 <= 1'b0;
                    bot_h1 <= mask_in;
                    bot_h2 <= 1'b0;
                end else begin
                    top_h2 <= top_h1;
                    top_h1 <= top_now;
                    mid_h2 <= mid_h1;
                    mid_h1 <= mid_now;
                    bot_h2 <= bot_h1;
                    bot_h1 <= mask_in;
                end
            end else begin
                mask_out <= 1'b0;
            end
        end
    end

endmodule
