package NocRegNiTb;

import Vector::*;
import RegIf::*;
import Waist::*;
import Stream::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocTopo::*;
import NocRouter::*;
import NocNi::*;
import NocStream::*;

(* synthesize *)
module mkNocRegNiTb(Empty);
  // 1. RegTarget / RegManager NoC interconnect over 2x2 Mesh (2 VCs, 64-bit flit)
  Mesh#(2, 2) meshTopo = Mesh;
  VcNetwork#(4, 2, 64) regNet <- mkVcNetwork(meshTopo, ArbRR, 4, False);

  Vector#(2, AddrRule#(32)) regSam = newVector;
  regSam[0] = AddrRule { base: 32'h1000_0000, span: 32'h0000_1000, dest: 1 };
  regSam[1] = AddrRule { base: 32'h2000_0000, span: 32'h0000_1000, dest: 2 };

  NocRegInitiator#(32, 32) rInit0 <- mkNocRegInitiator(0, 0, 1, regSam, 4);
  NocRegInitiator#(32, 32) rInit3 <- mkNocRegInitiator(3, 0, 1, regSam, 4);
  NocRegResponder#(32, 32) rResp1 <- mkNocRegResponder(1, 1, 4);
  NocRegResponder#(32, 32) rResp2 <- mkNocRegResponder(2, 1, 4);

  mkConnection(rInit0.nocTx, regNet.inject[0]); mkConnection(regNet.deliver[0], rInit0.nocRx);
  mkConnection(rResp1.nocTx, regNet.inject[1]); mkConnection(regNet.deliver[1], rResp1.nocRx);
  mkConnection(rResp2.nocTx, regNet.inject[2]); mkConnection(regNet.deliver[2], rResp2.nocRx);
  mkConnection(rInit3.nocTx, regNet.inject[3]); mkConnection(regNet.deliver[3], rInit3.nocRx);

  // Backing RegIf devices at node 1 (4-word R/W with byte strobes) and node 2 (XOR echo ROM).
  Vector#(4, Reg#(Bit#(32))) scratch <- replicateM(mkReg(32'h0));
  RegIf#(32, 32) dev1 = (interface RegIf;
    method ActionValue#(RegRsp#(32)) access(RegReq#(32, 32) r);
      Bit#(2) idx = r.addr[3:2];
      if (r.addr[31:4] != 0)
        return regErr;
      else if (r.write) begin
        scratch[idx] <= applyStrb(scratch[idx], r.wdata, r.wstrb);
        return regOk(0);
      end else begin
        return regOk(scratch[idx]);
      end
    endmethod
  endinterface);

  RegIf#(32, 32) dev2 = (interface RegIf;
    method ActionValue#(RegRsp#(32)) access(RegReq#(32, 32) r);
      if (r.write) return regErr;
      else return regOk(r.addr ^ 32'hA5A5_5A5A);
    endmethod
  endinterface);

  RegTarget#(32, 32) dev1T <- asTarget(dev1);
  RegTarget#(32, 32) dev2T <- asTarget(dev2);
  RegTarget#(32, 32) dev1W <- mkRegWindow(32'h1000_0000, dev1T);
  RegTarget#(32, 32) dev2W <- mkRegWindow(32'h2000_0000, dev2T);
  mkPipe(rResp1.mgr, dev1W);
  mkPipe(rResp2.mgr, dev2W);

  // 2. Wormhole Stream NI over P2P
  VcNetwork#(2, 2, 64) sNet <- mkVcNetwork(P2P, ArbRR, 2, False);
  WormholeStreamNi st0 <- mkWormholeStreamNi(0, 1, 0, 0, 1, 4);
  WormholeStreamNi st1 <- mkWormholeStreamNi(1, 0, 0, 0, 1, 4);
  mkConnection(st0.nocTx, sNet.inject[0]); mkConnection(sNet.deliver[0], st0.nocRx);
  mkConnection(st1.nocTx, sNet.inject[1]); mkConnection(sNet.deliver[1], st1.nocRx);

  Reg#(UInt#(32)) cyc     <- mkReg(0);
  Reg#(Bool)      badReg0 <- mkReg(False);
  Reg#(Bool)      badReg3 <- mkReg(False);
  Reg#(Bool)      badSt   <- mkReg(False);
  rule tick;
    cyc <= cyc + 1;
    if (cyc > 6000) begin
      $display("FAILED noc_reg_ni TIMEOUT at cycle %0d", cyc);
      $finish(1);
    end
  endrule

  // ---- Reg NI Sequence (node 0 & simultaneous node 3 read) ----
  Reg#(UInt#(4)) rStep0 <- mkReg(0);
  Reg#(UInt#(4)) rStep3 <- mkReg(0);
  Reg#(Bool)     rIss0  <- mkReg(False);
  Reg#(Bool)     rIss3  <- mkReg(False);

  rule reg_drv0;
    Bool v = (rStep0 < 5) && !rIss0;
    RegReq#(32, 32) q = unpack(0);
    case (rStep0)
      0: q = RegReq { addr: 32'h1000_0004, write: True,  wdata: 32'h1234_5678, wstrb: 4'hF };
      1: q = RegReq { addr: 32'h1000_0004, write: True,  wdata: 32'h00AA_0000, wstrb: 4'b0100 };
      2: q = RegReq { addr: 32'h1000_0004, write: False, wdata: 0,            wstrb: 0 };
      3: q = RegReq { addr: 32'h2000_0010, write: False, wdata: 0,            wstrb: 0 };
      4: q = RegReq { addr: 32'hDEAD_0000, write: False, wdata: 0,            wstrb: 0 };
    endcase
    rInit0.tgt.req(v, q);
    Bool     nextIss  = rIss0;
    UInt#(4) nextStep = rStep0;
    if (v && rInit0.tgt.ready)
      nextIss = True;
    if (rInit0.tgt.rspValid) begin
      let x = rInit0.tgt.rsp;
      Bool err = False;
      case (rStep0)
        0: if (x.err) err = True;
        1: if (x.err) err = True;
        2: if (x.err || x.rdata != 32'h12AA_5678) err = True;
        3: if (x.err || x.rdata != 32'hA5A5_5A4A) err = True;
        4: if (!x.err) err = True;
      endcase
      if (err) badReg0 <= True;
      nextIss  = False;
      nextStep = rStep0 + 1;
    end
    rIss0  <= nextIss;
    rStep0 <= nextStep;
  endrule

  rule reg_drv3;
    Bool v = (rStep3 == 0) && !rIss3;
    rInit3.tgt.req(v, RegReq { addr: 32'h2000_0020, write: False, wdata: 0, wstrb: 0 });
    Bool     nextIss  = rIss3;
    UInt#(4) nextStep = rStep3;
    if (v && rInit3.tgt.ready) nextIss = True;
    if (rInit3.tgt.rspValid) begin
      let x = rInit3.tgt.rsp;
      if (x.err || x.rdata != (32'h0000_0020 ^ 32'hA5A5_5A5A)) badReg3 <= True;
      nextIss  = False;
      nextStep = 1;
    end
    rIss3  <= nextIss;
    rStep3 <= nextStep;
  endrule

  // ---- Wormhole Stream NI Sequence (1-beat Single + 3-beat Burst) ----
  Reg#(UInt#(4)) sTx <- mkReg(0);
  Reg#(UInt#(4)) sRx <- mkReg(0);

  rule st_tx;
    Bool v = sTx < 4;
    Beat#(32, 4) b = Beat { data: 0, keep: 4'hF, last: True };
    case (sTx)
      0: b = Beat { data: 32'hFACE_0001, keep: 4'hF, last: True };
      1: b = Beat { data: 32'h1111_0002, keep: 4'hF, last: False };
      2: b = Beat { data: 32'h2222_0003, keep: 4'hF, last: False };
      3: b = Beat { data: 32'h3333_0004, keep: 4'h3, last: True };
    endcase
    st0.snk.beat(v, b);
    if (v && st0.snk.ready) sTx <= sTx + 1;
  endrule

  rule st_idle_tx;
    st1.snk.beat(False, unpack(0));
  endrule

  rule st_rx;
    st1.src.ready(True);
    st0.src.ready(True);
    if (st1.src.valid) begin
      let b = st1.src.data;
      Bool err = False;
      case (sRx)
        0: if (b.data != 32'hFACE_0001 || b.keep != 4'hF || !b.last) err = True;
        1: if (b.data != 32'h1111_0002 || b.keep != 4'hF || b.last)  err = True;
        2: if (b.data != 32'h2222_0003 || b.keep != 4'hF || b.last)  err = True;
        3: if (b.data != 32'h3333_0004 || b.keep != 4'h3 || !b.last) err = True;
      endcase
      if (err) badSt <= True;
      sRx <= sRx + 1;
    end
  endrule

  rule finish (rStep0 == 5 && rStep3 == 1 && sRx == 4);
    Bool anyBad = badReg0 || badReg3 || badSt;
    if (anyBad) begin
      $display("FAILED noc_reg_ni check failed reg0=%0d reg3=%0d st=%0d cycle %0d",
               badReg0, badReg3, badSt, cyc);
      $finish(1);
    end
    $display("PASS noc_reg_ni: RegIf SAM+strobes+err and Wormhole Stream NI passed in %0d cycles", cyc);
    $finish(0);
  endrule
endmodule

endpackage
