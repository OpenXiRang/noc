package NocExtTb;

import Vector::*;
import GetPut::*;
import Stream::*;
import Noc::*;
import NocStream::*;

(* synthesize *)
module mkNocExtTb(Empty);
  Line#(4)         lineTopo = Line;
  Network#(4, 16)  lineNet  <- mkNetwork(lineTopo);
  RingVcIfc#(4, 16) ringNet <- mkRingVc;
  Network#(2, 16)  stNet    <- mkNetwork(P2P);

  NocStreamPort#(16) p0 <- mkNocPortToStream(stNet.inject[0], stNet.deliver[0], 0, 1);
  NocStreamPort#(16) p1 <- mkNocPortToStream(stNet.inject[1], stNet.deliver[1], 1, 0);

  Reg#(UInt#(32)) cyc <- mkReg(0);
  rule tick; cyc <= cyc + 1; endrule

  // 1. Line 4 all-to-all (each node sends 4 packets to each other node)
  Vector#(4, Reg#(UInt#(8))) sentL <- replicateM(mkReg(0));
  Vector#(4, Vector#(4, Reg#(UInt#(8)))) gotL <- replicateM(replicateM(mkReg(0)));
  Reg#(Bool) bad <- mkReg(False);

  for (Integer s = 0; s < 4; s = s + 1) begin
    rule sendL (sentL[s] < 12);
      UInt#(8) k = sentL[s];
      UInt#(8) d = (fromInteger(s) + 1 + (k % 3)) % 4;
      lineNet.inject[s].put(Pkt { dest: d, src: fromInteger(s), payload: zeroExtend(pack(k / 3)) });
      sentL[s] <= k + 1;
    endrule
    rule recvL;
      let p <- lineNet.deliver[s].get;
      if (p.dest != fromInteger(s) || p.payload != zeroExtend(pack(gotL[s][p.src]))) bad <= True;
      gotL[s][p.src] <= gotL[s][p.src] + 1;
    endrule
  end

  // 2. RingVc 4 all-to-all including dateline crossings (3->0->1, 2->3->0)
  Vector#(4, Reg#(UInt#(8))) sentR <- replicateM(mkReg(0));
  Vector#(4, Vector#(4, Reg#(UInt#(8)))) gotR <- replicateM(replicateM(mkReg(0)));

  for (Integer s = 0; s < 4; s = s + 1) begin
    rule sendR (sentR[s] < 12);
      UInt#(8) k = sentR[s];
      UInt#(8) d = (fromInteger(s) + 1 + (k % 3)) % 4;
      ringNet.inject[s].put(Pkt { dest: d, src: fromInteger(s), payload: zeroExtend(pack(k / 3)) });
      sentR[s] <= k + 1;
    endrule
    rule recvR;
      let p <- ringNet.deliver[s].get;
      if (p.dest != fromInteger(s) || p.payload != zeroExtend(pack(gotR[s][p.src]))) bad <= True;
      gotR[s][p.src] <= gotR[s][p.src] + 1;
    endrule
  end

  // 3. Stream port adapter over P2P
  Reg#(UInt#(8)) stSent <- mkReg(0);
  Reg#(UInt#(8)) stGot  <- mkReg(0);

  rule st_tx;
    Bool v = stSent < 8;
    p0.snk.beat(v, Beat { data: zeroExtend(pack(stSent)) + 16'h4400, keep: 1, last: True });
    if (v && p0.snk.ready) stSent <= stSent + 1;
  endrule

  rule st_rx;
    Bool rdy = (cyc > 20);
    p1.src.ready(rdy);
    if (p1.src.valid && rdy) begin
      if (p1.src.data.data != zeroExtend(pack(stGot)) + 16'h4400) bad <= True;
      stGot <= stGot + 1;
    end
  endrule

  rule st_idle_rx;
    p0.src.ready(True);
  endrule

  rule st_idle_tx;
    p1.snk.beat(False, unpack(0));
  endrule

  function Bool allDone;
    Bool ok = (stGot == 8);
    for (Integer d = 0; d < 4; d = d + 1)
      for (Integer s = 0; s < 4; s = s + 1)
        if (s != d && (gotL[d][s] != 4 || gotR[d][s] != 4)) ok = False;
    return ok;
  endfunction

  rule fin (allDone || cyc > 5000);
    if (!allDone || bad) begin
      UInt#(8) sumL = 0;
      UInt#(8) sumR = 0;
      for (Integer d = 0; d < 4; d = d + 1)
        for (Integer s = 0; s < 4; s = s + 1) begin
          sumL = sumL + gotL[d][s];
          sumR = sumR + gotR[d][s];
        end
      $display("FAILED allDone=%0d bad=%0d stGot=%0d sumL=%0d sumR=%0d", allDone, bad, stGot, sumL, sumR);
      $finish(1);
    end else begin
      $display("PASS noc_ext: Line(4), 2-VC Ring(4), and Stream port adapter passed");
      $finish(0);
    end
  endrule
endmodule

endpackage
