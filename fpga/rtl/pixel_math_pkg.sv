
package pixel_math_pkg;
    function automatic logic [7:0] rgb565_luma(input logic [15:0] word_value);
        logic [7:0] r, g, b;
        logic [15:0] sum;
        r = {word_value[15:11], word_value[15:13]};
        g = {word_value[10:5], word_value[10:9]};
        b = {word_value[4:0], word_value[4:2]};
        sum = 16'd77*r + 16'd150*g + 16'd29*b;
        return sum[15:8];
    endfunction
endpackage
