`timescale 1ns/1ps
module muldiv_tb;
    logic clk = 0, resetn = 0, start = 0;
    logic [2:0] op;
    logic [31:0] a,b;
    wire done;
    wire [31:0] result;
    muldiv dut(.*);
    always #5 clk = ~clk;
    integer tests = 0;
    task automatic check(input logic [2:0] fn, input logic [31:0] x,y);
        logic [31:0] expected;
        logic [63:0] product;
        integer cycles;
        begin
            product = $signed(x) * $signed(y);
            case (fn)
                0: expected = product[31:0];
                1: expected = product[63:32];
                2: begin product = x*y; expected = product[63:32]; end
                4: expected = $signed(x) / $signed(y);
                5: expected = $signed(x) % $signed(y);
                6: expected = x/y;
                7: expected = x%y;
                default: $fatal(1, "bad opcode");
            endcase
            if (y == 0 && fn[2]) expected = fn[0] ? x : '1;
            @(negedge clk);
            op = fn; a = x; b = y; start = 1;
            @(negedge clk);
            op = 'x; a = 'x; b = 'x; start = 0;
            cycles = 0;
            while (done !== 1 && cycles < 35) begin
                @(negedge clk);
                cycles = cycles + 1;
            end
            if ((fn[2] ? !(cycles==2 || cycles==4 || cycles==6 || cycles==10 || cycles==14 || cycles==18) : cycles!=3) || result !== expected)
                $fatal(1, "op=%d a=%x b=%x expected=%x actual=%x cycles=%d",
                       fn,x,y,expected,result,cycles);
            @(negedge clk);
            if (done !== 1 || result !== expected) $fatal(1, "result not held");
            tests = tests + 1;
        end
    endtask
    logic [31:0] edgeval [0:8];
    initial begin
        edgeval[0]=0; edgeval[1]=1; edgeval[2]='1;
        edgeval[3]=32'h80000000; edgeval[4]=32'h7fffffff;
        edgeval[5]=32'h0000ffff; edgeval[6]=32'hffff0000;
        edgeval[7]=32'hfffeffff; edgeval[8]=32'h00010000;
        repeat(3) @(negedge clk);
        resetn=1;
        for (integer fn=0;fn<8;fn=fn+1) if (fn!=3) begin
            for (integer i=0;i<9;i=i+1)
                for (integer j=0;j<9;j=j+1)
                    check(fn[2:0], edgeval[i],edgeval[j]);
            repeat (1500) check(fn[2:0],$urandom,$urandom);
        end
        $display("muldiv PASS (%0d tests)",tests);
        $finish;
    end
endmodule
