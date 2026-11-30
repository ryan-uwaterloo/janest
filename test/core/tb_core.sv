// Self-checking testbench for core_top. Assembles a program with the isa_pkg
// encoders, runs it, and checks registers, peripheral traffic and cycle counts.
//
// The peripheral side is a valid/ready model with variable latency:
//   - writes are posted; accepted when req.valid & req.ready (no response)
//   - reads are accepted on the request handshake, answered RD_LAT cycles later
//     (RD_LAT=1 means resp.valid in the cycle right after the accept)
//
// Two modes (select with plusargs):
//   default            : req.ready always high, fixed read latency (+RD_LAT=<n>,
//                        default 1). Cycle counts are checked exactly.
//   +RANDOM            : random req.ready backpressure and random read latency
//                        (1..5). Functional checks are unchanged, cycle gaps are
//                        only checked as lower bounds, and a handshake-stability
//                        check runs on the request channel.
//
// Build: run Verilator with --binary --timing --top-module tb_core on
//   isa_pkg.sv core_flags_pkg.sv <core_req_if / core_resp_if files> core_top.sv tb_core.sv
//   (add -Wno-WIDTH). Run it once plain and once with +RANDOM (and a few +RD_LAT=n).
//
// Assumes core_req_if has {valid, ready, addr[7:0], we, core, data[15:0]} and
// core_resp_if has {valid, ready, data[15:0], core}, and neither has ports.
module tb_core;
  import isa_pkg::*;
  import core_flags_pkg::*;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  // ---- mode ---------------------------------------------------------------
  bit rand_mode;
  int rd_lat_fixed;
  initial begin
    rand_mode = $test$plusargs("RANDOM");
    if (!$value$plusargs("RD_LAT=%d", rd_lat_fixed)) rd_lat_fixed = 1;
    if (rd_lat_fixed < 1) rd_lat_fixed = 1;
  end

  // ---- DUT hookup ---------------------------------------------------------
  logic [15:0] mem_addr, mem_rdata;
  flags_t      flags_i = '0;
  logic        halt_done;
  flags_t      halt_mask;

  core_req_if  req_if();
  core_resp_if resp_if();

  core_top dut (
    .clk, .rst_n,
    .mem_addr, .mem_rdata,
    .req  (req_if),
    .resp (resp_if),
    .flags_i, .halt_done, .halt_mask
  );

  // ---- instruction memory model -------------------------------------------
  instr_t imem [256];
  always_ff @(posedge clk) mem_rdata <= imem[mem_addr[8:1]];   // synchronous read

  // ---- peripheral model ---------------------------------------------------
  logic [15:0] ext_mem [256];

  // request side: ready is a registered (valid-independent) signal
  logic ready_r = 1'b1;
  always_ff @(posedge clk)
    ready_r <= rand_mode ? ($urandom_range(9) < 7) : 1'b1;
  assign req_if.ready = ready_r;

  wire req_fire  = req_if.valid & req_if.ready;
  wire rd_fire   = req_fire & ~req_if.we;
  wire wr_fire   = req_fire &  req_if.we;
  wire resp_fire = resp_if.valid & resp_if.ready;

  // response side: single outstanding read
  logic        rd_busy = 1'b0;
  int          rd_cnt  = 0;
  logic [15:0] rd_data_q;

  assign resp_if.valid = rd_busy && (rd_cnt == 0);
  assign resp_if.data  = rd_data_q;
  assign resp_if.core  = 1'b0;

  int rde_strobes = 0;     // read requests accepted
  int resp_count  = 0;     // responses consumed
  int cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  always @(posedge clk) begin
    if (resp_fire) begin
      rd_busy    <= 1'b0;
      resp_count <= resp_count + 1;
    end else if (rd_busy && rd_cnt > 0) begin
      rd_cnt <= rd_cnt - 1;
    end

    if (rd_fire) begin
      if (rd_busy) begin
        $display("FAIL read request accepted while a read is outstanding");
        errors++;
      end
      rd_busy     <= 1'b1;
      rd_cnt      <= (rand_mode ? $urandom_range(5, 1) : rd_lat_fixed) - 1;
      rd_data_q   <= ext_mem[req_if.addr];
      rde_strobes <= rde_strobes + 1;
    end
  end

  int wr_cycle [256];
  int wr_count [256];
  logic done = 0;
  int halt_done_count = 0;
  int stall_cycles = 0;
  int halt_stall_total = 0;

  always @(posedge clk) begin
    if (wr_fire) begin
      ext_mem[req_if.addr]  <= req_if.data;
      wr_cycle[req_if.addr] <= cyc;
      wr_count[req_if.addr] <= wr_count[req_if.addr] + 1;
      if (req_if.addr == 8'hFF) done <= 1;
    end
    // flags model: an external source sets bit 0 after the core has been
    // stalled for 10 cycles; masked flags clear on halt_done
    if (dut.stall && dut.op == OP_HALT) begin
      stall_cycles <= stall_cycles + 1;
      halt_stall_total <= halt_stall_total + 1;
    end
    if (stall_cycles == 10) flags_i[0] <= 1'b1;
    if (halt_done) begin
      halt_done_count <= halt_done_count + 1;
      flags_i <= flags_i & ~halt_mask;
    end
  end

  // ---- protocol checks on the request channel -----------------------------
  // Once valid is raised it must stay up with stable fields until accepted;
  // core id must match the DUT's CORE_ID.
  logic        pv = 0, pr = 0, pwe;
  logic [7:0]  paddr;
  logic [15:0] pdata;
  logic        pcore;
  always @(posedge clk) if (rst_n) begin
    if (pv && !pr) begin
      if (!req_if.valid) begin
        $display("FAIL req.valid dropped before accept"); errors++;
      end else if (req_if.addr != paddr || req_if.we != pwe ||
                   req_if.data != pdata || req_if.core != pcore) begin
        $display("FAIL req fields changed while waiting for ready"); errors++;
      end
    end
    if (req_if.valid && req_if.core !== dut.CORE_ID) begin
      $display("FAIL req.core != CORE_ID"); errors++;
    end
    pv    <= req_if.valid;
    pr    <= req_if.ready;
    paddr <= req_if.addr;
    pwe   <= req_if.we;
    pdata <= req_if.data;
    pcore <= req_if.core;
  end

  // ---- checking -----------------------------------------------------------
  int errors = 0;
  task automatic check(string name, int got, int exp);
    if (got !== exp) begin
      $display("FAIL %-28s got 0x%0h expected 0x%0h", name, got, exp);
      errors++;
    end
  endtask

  // exact in fixed mode, lower bound in random mode
  task automatic check_gap(string name, int got, int exp);
    if (rand_mode) begin
      if (got < exp) begin
        $display("FAIL %-28s got %0d expected >= %0d", name, got, exp);
        errors++;
      end
    end else begin
      check(name, got, exp);
    end
  endtask

  // ---- tiny assembler -----------------------------------------------------
  int p;
  task automatic emit(instr_t i);
    imem[p>>1] = i;
    p += 2;
  endtask

  int loop_pc, jal_pc;

  initial begin
    for (int i = 0; i < 256; i++) begin
      imem[i]    = enc_addi(0, 0, 0);   // nop
      ext_mem[i] = '0;
      wr_cycle[i] = 0;
      wr_count[i] = 0;
    end
    p = 0;

    // --- arithmetic / ext port ---
    emit(enc_li(1, 5));
    emit(enc_li(2, 7));
    emit(enc_r(OP_ADD, 3, 1, 2));      // r3 = 12
    emit(enc_addi(4, 3, 4'hF));        // r4 = 11
    emit(enc_wre(8'h20, 3));           // ext[0x20] = 12
    emit(enc_rde(5, 8'h20));           // r5 = 12 (write -> read ordering to same address)
    emit(enc_wre(8'h3E, 5));           // ext[0x3E] = 12 (rd usable by the very next instruction)
    // --- cmp + taken blt skips two instructions ---
    emit(enc_cmp(1, 2));
    emit(enc_br(BR_BLT, 8'd3));
    emit(enc_li(6, 8'hAA));
    emit(enc_li(6, 8'hBB));
    emit(enc_li(7, 1));                // r7 = 1
    // --- bnz loop, 3 iterations ---
    emit(enc_li(8, 3));
    emit(enc_li(13, 0));
    loop_pc = p;
    emit(enc_addi(8, 8, 4'hF));
    emit(enc_addi(13, 13, 4'h1));      // iteration counter
    emit(enc_bnz(8, 8'hFE));           // offset -2 -> loop_pc
    emit(enc_wre(8'h3D, 13));          // ext[0x3D] = 3 iterations
    // --- jal skips one instruction, links pc+2 ---
    jal_pc = p;
    emit(enc_jal(9, 8'd2));
    emit(enc_li(10, 8'hEE));           // skipped
    emit(enc_wre(8'h3B, 9));           // expose the link value: ext[0x3B] = jal_pc + 2
    emit(enc_li(11, 8'h12));
    emit(enc_lui(11, 8'h34));          // r11 = 0x3412
    emit(enc_wre(8'h3C, 11));          // ext[0x3C] = 0x3412
    // --- jr ---
    emit(enc_li(12, p + 8));
    emit(enc_jr(12));
    emit(enc_li(13, 8'hEE));           // skipped
    emit(enc_li(13, 8'hEE));           // skipped
    // --- halt: stalls until flags[0], then completes ---
    emit(enc_li(1, 1));
    emit(enc_r(OP_HALT, 14, 1, 0));    // r14 = flags & 1
    emit(enc_wre(8'h39, 1));           // marker: must execute exactly once, after halt
    emit(enc_li(2, 1));
    emit(enc_r(OP_HALT, 13, 1, 2));    // polarity: wait for flag 0 low (already cleared) -> 1 cycle
    // --- logic / shifts ---
    emit(enc_li(1, 8'h80));
    emit(enc_lui(1, 8'h80));           // r1 = 0x8080
    emit(enc_li(2, 4));
    emit(enc_r(OP_RSA, 3, 1, 2));      // 0xF808
    emit(enc_r(OP_RSL, 4, 1, 2));      // 0x0808
    emit(enc_r(OP_LSL, 5, 1, 2));      // 0x0800
    emit(enc_r(OP_XOR, 6, 1, 5));      // 0x8880
    emit(enc_r(OP_AND, 7, 1, 3));      // 0x8000
    emit(enc_r(OP_OR,  8, 4, 5));      // 0x0808
    // --- signed vs unsigned compare: r1=0x8080 vs r2=4 -> lt_s=1, lt_u=0 ---
    emit(enc_cmp(1, 2));
    emit(enc_li(9, 0));
    emit(enc_br(BR_BLTU, 8'd2));       // not taken
    emit(enc_li(9, 8'h11));            // executes -> r9 = 0x11
    emit(enc_li(10, 0));
    emit(enc_br(BR_BGEU, 8'd2));       // taken
    emit(enc_li(10, 8'h22));           // skipped -> r10 = 0
    emit(enc_li(11, 0));
    emit(enc_br(BR_BLT, 8'd2));        // taken (signed)
    emit(enc_li(11, 8'h33));           // skipped -> r11 = 0
    emit(enc_cmp(1, 1));
    emit(enc_li(12, 0));
    emit(enc_br(BR_BEQ, 8'd2));        // taken
    emit(enc_li(12, 8'h44));           // skipped -> r12 = 0
    emit(enc_li(13, 0));
    emit(enc_br(BR_BNE, 8'd2));        // not taken
    emit(enc_li(13, 8'h55));           // r13 = 0x55
    // --- cycle counts, measured by write-accept timestamps ---
    emit(enc_li(1, 1));
    emit(enc_wre(8'h30, 0));           // A: not-taken path
    emit(enc_addi(0, 0, 0));           // nop (1 cycle)
    emit(enc_wre(8'h31, 0));           // expect gap 2
    emit(enc_wre(8'h32, 0));
    emit(enc_bnz(1, 8'd1));            // taken bnz to next instruction (2 cycles)
    emit(enc_wre(8'h33, 0));           // expect gap 3
    emit(enc_wre(8'h34, 0));
    emit(enc_jal(0, 8'd1));            // jal to next instruction (2 cycles)
    emit(enc_wre(8'h35, 0));           // expect gap 3
    emit(enc_wre(8'h36, 0));
    emit(enc_bnz(0, 8'd1));            // not taken (1 cycle)
    emit(enc_wre(8'h37, 0));           // expect gap 2
    emit(enc_wre(8'h38, 0));
    emit(enc_br(BR_BEQ, 8'd1));        // taken beq (2 cycles), flag_eq still set from cmp r1,r1
    emit(enc_wre(8'h3A, 0));           // expect gap 3
    emit(enc_wre(8'h40, 0));
    emit(enc_rde(2, 8'h20));           // rde = 1 (issue) + RD_LAT cycles
    emit(enc_wre(8'h41, 2));           // expect gap 2 + RD_LAT, r2 usable immediately: ext[0x41] = 12
    // --- back-to-back reads: each one must see its own response ---
    emit(enc_rde(15, 8'h3D));          // r15 = 3   (r3/r4 hold the shift results checked at the end)
    emit(enc_rde(2,  8'h3C));          // r2  = 0x3412
    emit(enc_wre(8'h42, 15));          // ext[0x42] = 3
    emit(enc_wre(8'h43, 2));           // ext[0x43] = 0x3412
    // --- done ---
    emit(enc_wre(8'hFF, 0));
    emit(enc_li(1, 1));
    emit(enc_bnz(1, 8'd0));            // spin

    repeat (4) @(posedge clk);
    rst_n = 1;

    fork
      begin wait (done); repeat (6) @(posedge clk); end
      begin repeat (rand_mode ? 40000 : 4000) @(posedge clk); $display("FAIL timeout"); errors++; end
    join_any

    // ---- results ----
    check("ext[0x20]",   ext_mem[8'h20], 16'd12);
    check("jal link",     ext_mem[8'h3B], jal_pc + 2);
    check("li+lui",       ext_mem[8'h3C], 16'h3412);
    check("loop iterations", ext_mem[8'h3D], 16'd3);
    check("r14 halt res", dut.regs[14], 16'd1);
    check("halt_done count", halt_done_count, 2);
    check("halt stalled >= 10", (halt_stall_total >= 10), 1);
    check("marker 0x39 count", wr_count[8'h39], 1);
    check("marker 0x39 value", ext_mem[8'h39], 16'd1);
    check("r13 final",    dut.regs[13], 16'h55);
    check("r12 final",    dut.regs[12], 16'd0);
    check("r11 final",    dut.regs[11], 16'd0);
    check("r10 final",    dut.regs[10], 16'd0);
    check("r9 final",     dut.regs[9],  16'h11);
    check("r8 final (or)",dut.regs[8],  16'h0808);
    check("r7 final (and)",dut.regs[7], 16'h8000);
    check("r6 final (xor)",dut.regs[6], 16'h8880);
    check("r5 final (lsl)",dut.regs[5], 16'h0800);
    check("r4 final (rsl)",dut.regs[4], 16'h0808);
    check("r3 final (rsa)",dut.regs[3], 16'hF808);

    check_gap("gap nt (nop)",        wr_cycle[8'h31] - wr_cycle[8'h30], 2);
    check_gap("gap taken bnz",       wr_cycle[8'h33] - wr_cycle[8'h32], 3);
    check_gap("gap jal",             wr_cycle[8'h35] - wr_cycle[8'h34], 3);
    check_gap("gap not-taken bnz",   wr_cycle[8'h37] - wr_cycle[8'h36], 2);
    check_gap("gap taken beq",       wr_cycle[8'h3A] - wr_cycle[8'h38], 3);
    check_gap("gap rde (1+RD_LAT+1)",wr_cycle[8'h41] - wr_cycle[8'h40], 2 + (rand_mode ? 1 : rd_lat_fixed));
    check("rde data",            ext_mem[8'h41], 16'd12);
    check("rde data (first)",    ext_mem[8'h3E], 16'd12);
    check("b2b rde data 0",      ext_mem[8'h42], 16'd3);
    check("b2b rde data 1",      ext_mem[8'h43], 16'h3412);

    // exactly one request/response per rde, exactly one write per wre,
    // regardless of backpressure and latency
    check("rde strobes",         rde_strobes, 4);
    check("rde responses",       resp_count,  4);
    check("no read outstanding", rd_busy, 0);
    for (int a = 8'h30; a <= 8'h3E; a++)
      check($sformatf("write count 0x%0h", a), wr_count[a], 1);
    check("write count 0x41", wr_count[8'h41], 1);
    check("write count 0x42", wr_count[8'h42], 1);
    check("write count 0x43", wr_count[8'h43], 1);

    if (errors == 0) $display("PASS: all checks (%s, RD_LAT=%0d)",
                              rand_mode ? "random" : "fixed", rd_lat_fixed);
    else             $display("FAILED: %0d errors", errors);
    $finish;
  end
endmodule