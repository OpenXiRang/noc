module noc_props (
  input logic        clk,
  input logic        rst_n,
  input logic [3:0]  vc_in,
  input logic [2:0]  dir_in,
  input logic [2:0]  dir_out,
  input logic [31:0] raw_hdr,
  input logic [31:0] addr
);
  logic [3:0]  vc_req, vc_rsp, vc_coh, vc_prom, vc_rst;
  logic        xy_ok;
  logic [31:0] rt_hdr;
  logic [8:0]  rt_hit;

  mkNocFormalTop dut (
    .CLK(clk),
    .RST_N(rst_n),
    .vcReqBase(vc_req),
    .vcRspBase(vc_rsp),
    .vcCohBase(vc_coh),
    .promoteVc_vc(vc_in),
    .promoteVc(vc_prom),
    .resetVc_vc(vc_in),
    .resetVc(vc_rst),
    .allowXY_inD(dir_in),
    .allowXY_outD(dir_out),
    .allowXY(xy_ok),
    .roundtripHdr_raw(raw_hdr),
    .roundtripHdr(rt_hdr),
    .routeAddr_addr(addr),
    .routeAddr(rt_hit)
  );

  always @(*) begin
    assume (dir_in <= 3'd4 && dir_out <= 3'd4);
    p_noc001_vc_hierarchy: assert ((vc_req < vc_rsp) && (vc_rsp < vc_coh));
    p_dateline_same_vnet:  assert ((vc_prom[3:1] == vc_in[3:1]) && (vc_rst[3:1] == vc_in[3:1]));
    // North=1, East=2, South=3, West=4
    if ((dir_in == 3'd1 || dir_in == 3'd3) && (dir_out == 3'd2 || dir_out == 3'd4)) begin
      p_xy_turn_acyclic: assert (xy_ok == 1'b0);
    end else begin
      p_xy_legal_turn:   assert (xy_ok == 1'b1);
    end
    p_hdr_bijection: assert (rt_hdr == raw_hdr);
    if (addr >= 32'h1000_0000 && addr < 32'h1000_1000) begin
      p_sam_hit0: assert (rt_hit == 9'h101);
    end else if (addr >= 32'h2000_0000 && addr < 32'h2000_1000) begin
      p_sam_hit1: assert (rt_hit == 9'h102);
    end else begin
      p_sam_miss: assert (rt_hit[8] == 1'b0);
    end
  end
endmodule
