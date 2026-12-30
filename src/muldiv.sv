// One outstanding instruction. done and result stay valid until start.
module muldiv (
    input  logic clk, resetn, start,
    input  logic [2:0] op,
    input  logic [31:0] a, b,
    output logic done,
    output logic [31:0] result
);
    // Each 17x17 product fits a DSP48E1. Only the high half of a signed
    // operand needs sign extension. The low halves are always positive.
    logic signed [16:0] ah, al, bh, bl;
    logic signed [33:0] ll, hl, lh, hh;
    logic signed [34:0] middle;
    logic [63:0] outer_terms;
    wire [47:0] upper = outer_terms[63:16] + {{13{middle[34]}}, middle};
    logic [2:0] mul_stage;
    logic mul_high;
    always_ff @(posedge clk) begin
        if (start) begin
            ah <= {op == 3'd1 && a[31], a[31:16]};
            bh <= {op == 3'd1 && b[31], b[31:16]};
            al <= {1'b0, a[15:0]};
            bl <= {1'b0, b[15:0]};
            mul_high <= op != 3'd0;
        end
        ll <= al * bl;
        hl <= ah * bl;
        lh <= al * bh;
        hh <= ah * bh;
        middle <= $signed({hl[33],hl}) + $signed({lh[33],lh});
        outer_terms <= {hh[31:0], ll[31:0]};
        if (!resetn) mul_stage <= 0;
        else if (start) mul_stage <= {2'b0, !op[2]};
        else mul_stage <= mul_stage << 1;
    end

    // Radix-4 restoring division with a parallel leading-zero test.
    // For a zero divisor, quotient=0xffffffff and remainder=dividend.
    logic [31:0] quotient, remainder, divisor;
    logic [5:0] steps;
    logic negate, take_rem;
    wire signed_a = !op[1] && a[31];
    wire signed_b = !op[1] && b[31];
    logic [33:0] triple;
    wire [33:0] shifted = {remainder, quotient[31:30]};
    wire [34:0] diff1 = {1'b0,shifted} - {3'b0,divisor};
    wire [34:0] diff2 = {1'b0,shifted} - {2'b0,divisor,1'b0};
    wire [34:0] diff3 = {1'b0,shifted} - {1'b0,triple};
    wire [1:0] digit = {!diff2[34], !diff3[34] || (!diff1[34] && diff2[34])};
    wire [31:0] magnitude = take_rem ? remainder : quotient;
    always_ff @(posedge clk) begin
        if (!resetn) begin
            steps <= 0;
            result <= 32'b0;
            done <= 1'b0;
        end else if (start) begin
            done <= 1'b0;
            quotient <= signed_a ? -a : a;
            divisor <= signed_b ? -b : b;
            remainder <= 0;
            take_rem <= op[0];
            negate <= op[0] ? signed_a : ((signed_a ^ signed_b) && b != 0);
            steps <= op[2] ? 6'd18 : 6'd0;
        end else if (mul_stage[2]) begin
            result <= mul_high ? upper[47:16] : {upper[15:0], outer_terms[15:0]};
            done <= 1'b1;
        end else if (steps != 0) begin
            steps <= steps - 1'b1;
            if (steps == 1) begin
                result <= negate ? -magnitude : magnitude;
                done <= 1'b1;
            end else begin
                if (steps == 18) begin
                    triple <= {2'b0,divisor} + {1'b0,divisor,1'b0};
                    // The shift test seeds the first partial remainder.
                    // Every discarded quotient bit is known to be zero.
                    if ((quotient >> 0) < divisor) begin
                        remainder <= quotient >> 0;
                        quotient <= 0;
                        steps <= 1;
                    end else if ((quotient >> 4) < divisor) begin
                        remainder <= quotient >> 4;
                        quotient <= quotient << 28;
                        steps <= 3;
                    end else if ((quotient >> 8) < divisor) begin
                        remainder <= quotient >> 8;
                        quotient <= quotient << 24;
                        steps <= 5;
                    end else if ((quotient >> 16) < divisor) begin
                        remainder <= quotient >> 16;
                        quotient <= quotient << 16;
                        steps <= 9;
                    end else if ((quotient >> 24) < divisor) begin
                        remainder <= quotient >> 24;
                        quotient <= quotient << 8;
                        steps <= 13;
                    end
                end else begin
                    quotient <= {quotient[29:0],digit};
                    remainder <= !diff3[34] ? diff3[31:0] :
                                 !diff2[34] ? diff2[31:0] :
                                 !diff1[34] ? diff1[31:0] : shifted[31:0];
                end
            end
        end
    end
endmodule
