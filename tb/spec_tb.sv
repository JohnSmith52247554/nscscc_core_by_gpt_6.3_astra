// Standalone predictor test: wrong-path return rollback and same-edge recovery.
module spec_tb;
    bit clk,resetn,accept_fetch,recover,update,taken;
    bit [31:0] fetch_pc,packet_pc,branch_pc,branch_inst,branch_target;
    wire predict;
    wire [31:0] target;
    wire [1:0] slot;
    fetch_predictor dut(.*);
    task automatic tick;
        #1 clk=1; #1 clk=0; #1;
    endtask
    task automatic teach(input bit [31:0] pc,ins,to,input bit t);
        packet_pc=pc&~15;
        branch_pc=pc; branch_inst=ins; branch_target=to;
        taken=t; update=1;
        tick(); update=0;
    endtask
    task automatic issue_call_or_return(input bit [31:0] pc);
        fetch_pc=pc; accept_fetch=1; tick(); accept_fetch=0; tick();
    endtask
    task automatic check_ret(input bit [31:0] expected);
        fetch_pc='h200; #1;
        if (!predict || slot!=0 || target!==expected)
            $fatal(1,"wanted return PC %x, got %x",expected,target);
    endtask
    initial begin
        tick();
        resetn=1;
        recover=1;
        teach('h108,'h54000000,'h200,1);
        teach('h200,'h4c000020,'h10c,1);
        teach('h140,'h54000000,'h200,1);
        teach('h200,'h4c000020,'h144,1);
        check_ret('h144);
        recover=0;
        issue_call_or_return('h108);
        check_ret('h10c);
        recover=1; tick();
        check_ret('h144);
        teach('h108,'h54000000,'h200,1);
        check_ret('h10c);
        recover=0;
        issue_call_or_return('h140);
        check_ret('h144);
        issue_call_or_return('h200);
        check_ret('h10c);
        recover=1;
        teach('h200,'h4c000020,'h10c,1);
        check_ret('h10c);
        recover=0;
        fetch_pc='h290;
        // Ten prior outcomes and the current one select the fast
        // alternation path. Repeat the last outcome at the boundary
        // between runs to check that a broken pattern loses priority.
        for (int series=0;series<2;series++) begin
            for (int j=0;j<24;j++) begin
                teach('h290,'h58000000,'h2d0,j[0]^series[0]);
                if (dut.selected.bank[0].consult !== (j<10))
                    $fatal(1,"wrong pattern selection at series %d index %d",series,j);
                if (j>=10 && (predict!==(~(j[0]^series[0])) || (predict && target!='h2d0)))
                    $fatal(1,"alternation failed at series %d index %d",series,j);
            end
        end
        $display("spec_tb passed");
        $finish;
    end
endmodule
