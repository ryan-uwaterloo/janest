module core_req_top #(
  parameter int N = params::NUM_EXTERN
) (
  input logic clk,
  input logic rst_n,

  core_req_if.sink   in [2],
  core_req_if.source out [N]
);
  core_req_arb   u_arb (.clk, .rst_n, .in0(in[0]), .in1(in[1]), .out(arb_out));
  core_req_bcast u_bc  (.in(arb_out), .out(out));
endmodule