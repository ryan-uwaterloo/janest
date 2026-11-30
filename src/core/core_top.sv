// Core top level.
//
// Two-stage fetch / execute, one instruction in execute per cycle.
//
//   mem port  : 16-bit byte address -> 16-bit instruction, SYNCHRONOUS read
//               (data for mem_addr presented in cycle N is on mem_rdata in N+1).
//               Read-only: the ISA has no load/store, so this is instruction fetch.
//
//   req / resp: valid/ready channels towards the peripherals (via core_req_arb /
//               core_resp_arb). Peripheral latency is arbitrary.
//
//     wre : one request (we=1). Posted: the instruction completes in the cycle
//           the request is accepted (req.valid & req.ready). No response is
//           expected for writes. The pipeline stalls while req.ready is low.
//     rde : one request (we=0), then wait for the response. The instruction
//           completes in the cycle resp.valid & resp.ready, writing resp.data
//           to rd. The pipeline is stalled the whole time. Minimum 2 cycles.
//           A read side effect (e.g. FIFO pop) happens once, on the request
//           handshake.
//
//     At most one request per core is outstanding, so no tag is needed; the
//     response is routed back by the `core` field.
//
//   flags_i   : the core's 16-bit flags word, produced outside the core
//               (see core_flags_pkg). Sampled by halt.
//
// Timing:
//   - most instructions            : 1 cycle
//   - wre                          : 1 cycle + wait for req.ready
//   - rde                          : >= 2 cycles (issue + wait for response)
//   - taken branch / jal / jr      : 2 cycles (the sequentially fetched instruction is squashed)
//   - halt                         : 1 cycle if (flags ^ rs2) & rs1 != 0, otherwise it
//                                    stalls the pipeline until that is true
//
// halt_done pulses for one cycle when a halt completes; halt_mask is the rs1 mask
// of that halt. The flags logic should clear the masked flags on halt_done.
//
// Required interface changes (see notes in the reply):
//   core_req_if  : needs a `logic we;` field (source drives it, sink reads it)
//   core_resp_if : unchanged (valid, ready, data, core)

module core_top
  import isa_pkg::*;
  import core_flags_pkg::*;
#(
  parameter logic [15:0] RESET_PC = 16'h0000,  // must be even
  parameter logic        CORE_ID  = 1'b0
) (
  input  logic        clk,
  input  logic        rst_n,          // synchronous, active low

  // instruction memory (read-only, synchronous)
  output logic [15:0] mem_addr,
  input  logic [15:0] mem_rdata,

  // peripheral request / response
  core_req_if.source  req,
  core_resp_if.sink   resp,

  // halt / flags interface
  input  flags_t      flags_i,
  output logic        halt_done,
  output flags_t      halt_mask
);

  // ---------------------------------------------------------------------------
  // Fetch / pipeline state
  // ---------------------------------------------------------------------------
  logic [15:0] fetch_pc;     // address being fetched this cycle (= mem_addr)
  logic [15:0] pc_q;         // address of the instruction currently in execute
  logic        exec_valid;   // execute stage holds a real (non-squashed) instruction
  logic        replay;       // execute uses instr_q: a stalled instruction, mem_rdata is ignored
  instr_t      instr_q;      // stalled instruction held while waiting

  instr_t      instr;
  assign instr    = replay ? instr_q : mem_rdata;
  assign mem_addr = fetch_pc;

  // ---------------------------------------------------------------------------
  // Decode
  // ---------------------------------------------------------------------------
  opcode_e     op;
  br_op_e      br_op;
  reg_t        rd, rs1, rs2;
  logic [3:0]  imm4;
  logic [7:0]  imm8;
  logic [7:0]  off8;         // beq..bgeu / jal offset
  logic [15:0] br_disp;      // sign-extended {off, 1'b0}

  assign op    = get_op(instr);
  assign br_op = get_br_op(instr);
  assign rd    = instr[11:8];
  assign rs1   = instr[7:4];
  assign rs2   = instr[3:0];
  assign imm4  = instr[3:0];
  assign imm8  = instr[7:0];

  always_comb begin
    if (op == OP_BNZ) off8 = bnz_offset(instr);
    else              off8 = instr[7:0];
    br_disp = {{(16-PC_W){off8[7]}}, br_displacement(off8)};
  end

  // ---------------------------------------------------------------------------
  // Register file: 16 x 16, r0 hardwired to zero, 3 read ports (lui reads rd)
  // ---------------------------------------------------------------------------
  data_t regs [1:15];
  data_t rs1_val, rs2_val, rd_val;

  assign rs1_val = (rs1 == '0) ? '0 : regs[rs1];
  assign rs2_val = (rs2 == '0) ? '0 : regs[rs2];
  assign rd_val  = (rd  == '0) ? '0 : regs[rd];

  // ---------------------------------------------------------------------------
  // Branch status, set by cmp and held until the next cmp
  // ---------------------------------------------------------------------------
  logic flag_eq, flag_lt_s, flag_lt_u;

  // ---------------------------------------------------------------------------
  // Execute
  // ---------------------------------------------------------------------------
  logic        wb_en;
  data_t       wb_data;
  logic        redirect;
  logic [15:0] redirect_pc;
  logic        stall;
  logic        cmp_en;
  logic        br_taken;
  flags_t      halt_res;

  // rde transaction state: request has been accepted, waiting for the response
  logic        req_sent;
  logic        rde_issue;     // rde request handshake this cycle
  logic        rde_done;      // rde response handshake this cycle

  assign halt_res = (flags_i ^ rs2_val) & rs1_val;

  always_comb begin
    wb_en       = 1'b0;
    wb_data     = '0;
    redirect    = 1'b0;
    redirect_pc = '0;
    stall       = 1'b0;
    cmp_en      = 1'b0;
    br_taken    = 1'b0;
    halt_done   = 1'b0;
    halt_mask   = '0;

    // request defaults. valid never depends on ready, ready never depends on valid.
    req.valid   = 1'b0;
    req.we      = 1'b0;
    req.addr    = instr[7:0];     // rde: extern_addr = [7:0]
    req.data    = rs2_val;
    req.core    = CORE_ID;
    resp.ready  = 1'b0;

    if (exec_valid) begin
      case (op)
        OP_ADD:  begin wb_en = 1'b1; wb_data = rs1_val + rs2_val; end
        OP_OR:   begin wb_en = 1'b1; wb_data = rs1_val | rs2_val; end
        OP_XOR:  begin wb_en = 1'b1; wb_data = rs1_val ^ rs2_val; end
        OP_AND:  begin wb_en = 1'b1; wb_data = rs1_val & rs2_val; end
        OP_LSL:  begin wb_en = 1'b1; wb_data = rs1_val << rs2_val; end
        OP_RSL:  begin wb_en = 1'b1; wb_data = rs1_val >> rs2_val; end
        OP_RSA:  begin wb_en = 1'b1; wb_data = data_t'($signed(rs1_val) >>> rs2_val); end
        OP_ADDI: begin wb_en = 1'b1; wb_data = rs1_val + sext_imm4(imm4); end

        OP_LI:   begin wb_en = 1'b1; wb_data = {8'h00, imm8}; end
        OP_LUI:  begin wb_en = 1'b1; wb_data = {imm8, rd_val[7:0]}; end

        // wre: extern_addr = instr[11:4], data = rs2. Posted write: done when
        // the request is accepted; stall until then.
        OP_WRE: begin
          req.valid = 1'b1;
          req.we    = 1'b1;
          req.addr  = instr[11:4];
          stall     = !req.ready;
        end

        // rde: rd = ext[extern_addr].
        //   !req_sent: present the request, stall (also in the accept cycle).
        //    req_sent: wait for the response, stall until it arrives.
        OP_RDE: begin
          if (!req_sent) begin
            req.valid = 1'b1;
            stall     = 1'b1;
          end else begin
            resp.ready = 1'b1;
            if (resp.valid) begin
              wb_en   = 1'b1;
              wb_data = resp.data;
            end else begin
              stall = 1'b1;
            end
          end
        end

        OP_BNZ: begin
          if (rs1_val != '0) begin
            redirect    = 1'b1;
            redirect_pc = pc_q + br_disp;
          end
        end

        OP_JAL: begin
          wb_en       = 1'b1;
          wb_data     = pc_q + 16'd2;
          redirect    = 1'b1;
          redirect_pc = pc_q + br_disp;
        end

        OP_BR: begin
          case (br_op)
            BR_CMP: cmp_en = 1'b1;
            BR_JR: begin
              redirect    = 1'b1;
              redirect_pc = {rs1_val[15:1], 1'b0};
            end
            BR_BEQ, BR_BNE, BR_BLT, BR_BGE, BR_BLTU, BR_BGEU: begin
              case (br_op)
                BR_BEQ:  br_taken =  flag_eq;
                BR_BNE:  br_taken = ~flag_eq;
                BR_BLT:  br_taken =  flag_lt_s;
                BR_BGE:  br_taken = ~flag_lt_s;
                BR_BLTU: br_taken =  flag_lt_u;
                default: br_taken = ~flag_lt_u;   // BR_BGEU
              endcase
              if (br_taken) begin
                redirect    = 1'b1;
                redirect_pc = pc_q + br_disp;
              end
            end
            default: ;   // undefined sub-opcode: treated as nop
          endcase
        end

        OP_HALT: begin
          if (halt_res != '0) begin
            halt_done = 1'b1;
            halt_mask = rs1_val;
            wb_en     = 1'b1;
            wb_data   = halt_res;
          end else begin
            stall = 1'b1;
          end
        end

        default: ;
      endcase
    end
  end

  assign rde_issue = req.valid  & req.ready  & ~req.we;
  assign rde_done  = resp.valid & resp.ready;

  // ---------------------------------------------------------------------------
  // State update
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fetch_pc   <= RESET_PC;
      pc_q       <= RESET_PC;
      exec_valid <= 1'b0;
      replay     <= 1'b0;
      instr_q    <= '0;
      flag_eq    <= 1'b0;
      flag_lt_s  <= 1'b0;
      flag_lt_u  <= 1'b0;
      req_sent   <= 1'b0;
    end else begin
      if (rde_done)       req_sent <= 1'b0;
      else if (rde_issue) req_sent <= 1'b1;

      if (stall) begin
        // hold everything; keep this instruction and ignore what mem returns.
        // The stall can last any number of cycles: mem_addr is held, so the
        // memory keeps returning the next instruction for when we resume.
        replay  <= 1'b1;
        instr_q <= instr;
      end else begin
        replay     <= 1'b0;
        pc_q       <= fetch_pc;
        exec_valid <= !redirect;   // on a redirect, the instruction fetched in parallel is squashed
        fetch_pc   <= redirect ? redirect_pc : fetch_pc + 16'd2;
      end

      if (cmp_en) begin
        flag_eq   <= (rs1_val == rs2_val);
        flag_lt_s <= ($signed(rs1_val) < $signed(rs2_val));
        flag_lt_u <= (rs1_val < rs2_val);
      end
    end
  end

  // The register file is not reset (saves area); registers read as X in
  // simulation until the firmware writes them.
  always_ff @(posedge clk) begin
    if (wb_en && rd != '0) regs[rd] <= wb_data;
  end

endmodule : core_top