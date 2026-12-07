module basys3_vga_square (
    input logic clk,
    input logic btnU, btnD, btnL, btnR, btnC,
    output logic [3:0] red, green, blue,
    output logic hsync, vsync
);
    // 100 MHz board clock, with a 25 MHz pixel enable.
    logic [1:0] divider = 0;
    logic [9:0] x = 0, y = 0;
    logic [9:0] square_x = 304, square_y = 224;
    logic [4:0] buttons_meta = 0, buttons_sync = 0, pressed = 0;

    always_ff @(posedge clk) begin
        divider <= divider + 2'd1;
        buttons_meta <= {btnC, btnU, btnD, btnL, btnR};
        buttons_sync <= buttons_meta;
        pressed <= pressed | buttons_sync;

        if (divider == 2'd3) begin
            if (x == 10'd799) begin
                x <= 0;
                if (y == 10'd524) begin
                    y <= 0;
                    pressed <= buttons_sync;
                    if (pressed[4]) begin
                        square_x <= 304;
                        square_y <= 224;
                    end else begin
                        if (pressed[1] && !pressed[0] && square_x >= 8)
                            square_x <= square_x - 10'd8;
                        if (pressed[0] && !pressed[1] && square_x <= 600)
                            square_x <= square_x + 10'd8;
                        if (pressed[3] && !pressed[2] && square_y >= 8)
                            square_y <= square_y - 10'd8;
                        if (pressed[2] && !pressed[3] && square_y <= 440)
                            square_y <= square_y + 10'd8;
                    end
                end else begin
                    y <= y + 10'd1;
                end
            end else begin
                x <= x + 10'd1;
            end
        end
    end

    always_comb begin
        hsync = !(x >= 656 && x < 752);
        vsync = !(y >= 490 && y < 492);
        {red, green, blue} = 12'h000;
        if (x < 640 && y < 480) begin
            {red, green, blue} = 12'h124;
            if (x >= square_x && x < square_x + 10'd32 &&
                y >= square_y && y < square_y + 10'd32)
                {red, green, blue} = 12'h3FC;
        end
    end
endmodule
