package NocBenchTb;

import Vector::*;
import GetPut::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocTopo::*;
import NocRouter::*;

// BookSim-style synthetic traffic suite across Mesh, BiRing, Torus, Star5 (1-VC), and CMesh Concentrator.
(* synthesize *)
module mkNocBenchTb(Empty);
  // 1. Bit-Complement on 2x2 Mesh (ArbMatrix)
  Mesh#(2, 2) meshTopo = Mesh;
  VcNetwork#(4, 2, 64) meshNet <- mkVcNetwork(meshTopo, ArbMatrix, 2, False);
  Vector#(4, FlitEp#(2, 64)) mEp <- replicateM(mkFlitEndpoint(2));

  // 2. Tornado on 4-node BiRing (ArbRR, 2 VCs)
  BiRing#(4) ringTopo = BiRing;
  VcNetwork#(4, 2, 64) ringNet <- mkVcNetwork(ringTopo, ArbRR, 2, False);
  Vector#(4, FlitEp#(2, 64)) rEp <- replicateM(mkFlitEndpoint(2));

  // 3. Star5 hub-and-spoke all-to-all (1 VC, exercises nVc == 1 edge case)
  Star5 starTopo = Star5;
  VcNetwork#(5, 1, 64) starNet <- mkVcNetwork(starTopo, ArbRR, 2, False);
  Vector#(5, FlitEp#(1, 64)) sEp <- replicateM(mkFlitEndpoint(2));

  // 4. CMesh: 4 endpoints concentrated onto 2 P2P router nodes (conc=2, ArbQos)
  VcNetwork#(2, 2, 64) cmNet <- mkVcNetwork(P2P, ArbQos, 2, False);
  Concentrator#(2, 2, 64) conc0 <- mkConcentrator(0, ArbQos, 2);
  Concentrator#(2, 2, 64) conc1 <- mkConcentrator(0, ArbQos, 2);
  Vector#(4, FlitEp#(2, 64)) cEp <- replicateM(mkFlitEndpoint(2));

  for (Integer i = 0; i < 4; i = i + 1) begin
    mkConnection(mEp[i].nocTx, meshNet.inject[i]);
    mkConnection(meshNet.deliver[i], mEp[i].nocRx);
    mkConnection(rEp[i].nocTx, ringNet.inject[i]);
    mkConnection(ringNet.deliver[i], rEp[i].nocRx);
  end
  for (Integer i = 0; i < 5; i = i + 1) begin
    mkConnection(sEp[i].nocTx, starNet.inject[i]);
    mkConnection(starNet.deliver[i], sEp[i].nocRx);
  end
  mkConnection(conc0.netTx, cmNet.inject[0]); mkConnection(cmNet.deliver[0], conc0.netRx);
  mkConnection(conc1.netTx, cmNet.inject[1]); mkConnection(cmNet.deliver[1], conc1.netRx);
  for (Integer k = 0; k < 2; k = k + 1) begin
    mkConnection(cEp[k].nocTx, conc0.epIn[k]);     mkConnection(conc0.epOut[k], cEp[k].nocRx);
    mkConnection(cEp[k+2].nocTx, conc1.epIn[k]);   mkConnection(conc1.epOut[k], cEp[k+2].nocRx);
  end

  Reg#(UInt#(32))        cyc  <- mkReg(0);
  Vector#(4, Reg#(Bool)) badM <- replicateM(mkReg(False));
  Vector#(4, Reg#(Bool)) badR <- replicateM(mkReg(False));
  Vector#(5, Reg#(Bool)) badS <- replicateM(mkReg(False));
  Reg#(Bool)             badC <- mkReg(False);
  rule tick;
    cyc <= cyc + 1;
    if (cyc > 8000) begin
      $display("FAILED noc_bench TIMEOUT at cycle %0d", cyc);
      $finish(1);
    end
  endrule

  // ---- 1. Bit-Complement on Mesh (dest = 3 - src, 6 single flits each) ----
  Vector#(4, Reg#(UInt#(8))) mTx <- replicateM(mkReg(0));
  Vector#(4, Reg#(UInt#(8))) mRx <- replicateM(mkReg(0));
  for (Integer s = 0; s < 4; s = s + 1) begin
    rule m_tx (mTx[s] < 6);
      UInt#(8) d = 3 - fromInteger(s);
      FlitHdr hdr = FlitHdr { dest: d, src: fromInteger(s), vnet: 0, qos: 1, txnId: 0, opcode: 1, rsvd: 0 };
      mEp[s].put.put(Flit { kind: FlitSingle, vc: 0, vnet: 0, qos: 1, payload: {24'h112233, pack(mTx[s]), packHdr(hdr)} });
      mTx[s] <= mTx[s] + 1;
    endrule
    rule m_rx;
      let f <- mEp[s].get.get;
      FlitHdr hdr = unpackHdr(truncate(f.payload));
      if (hdr.dest != fromInteger(s) || hdr.src != (3 - fromInteger(s)) || f.payload[39:32] != pack(mRx[s]))
        badM[s] <= True;
      mRx[s] <= mRx[s] + 1;
    endrule
  end

  // ---- 2. Tornado on BiRing (dest = (src + 2) % 4, 4 two-flit packets each) ----
  Vector#(4, Reg#(UInt#(8))) rTx <- replicateM(mkReg(0));
  Vector#(4, Reg#(Bool))     rTxT <- replicateM(mkReg(False));
  Vector#(4, Reg#(UInt#(8))) rRx <- replicateM(mkReg(0));
  Vector#(4, Reg#(Bool))     rRxT <- replicateM(mkReg(False));
  for (Integer s = 0; s < 4; s = s + 1) begin
    rule r_tx (rTx[s] < 4);
      UInt#(8) d = (fromInteger(s) + 2) % 4;
      FlitHdr hdr = FlitHdr { dest: d, src: fromInteger(s), vnet: 0, qos: 1, txnId: truncate(pack(rTx[s])), opcode: 2, rsvd: 0 };
      if (!rTxT[s]) begin
        rEp[s].put.put(Flit { kind: FlitHead, vc: 0, vnet: 0, qos: 1, payload: {24'h556677, pack(rTx[s]), packHdr(hdr)} });
        rTxT[s] <= True;
      end else begin
        rEp[s].put.put(Flit { kind: FlitTail, vc: 0, vnet: 0, qos: 1, payload: 64'hAA00_0000_0000_0000 + zeroExtend(pack(rTx[s])) });
        rTxT[s] <= False;
        rTx[s]  <= rTx[s] + 1;
      end
    endrule
    rule r_rx;
      let f <- rEp[s].get.get;
      Bool err = False;
      if (!rRxT[s]) begin
        FlitHdr hdr = unpackHdr(truncate(f.payload));
        if (f.kind != FlitHead || hdr.dest != fromInteger(s) || f.payload[39:32] != pack(rRx[s])) err = True;
        rRxT[s] <= True;
      end else begin
        if (f.kind != FlitTail || f.payload != (64'hAA00_0000_0000_0000 + zeroExtend(pack(rRx[s])))) err = True;
        rRxT[s] <= False;
        rRx[s]  <= rRx[s] + 1;
      end
      if (err) badR[s] <= True;
    endrule
  end

  // ---- 3. Star5 All-to-All (1-VC) ----
  Vector#(5, Reg#(UInt#(8))) sTx <- replicateM(mkReg(0));
  Vector#(5, Vector#(5, Reg#(UInt#(8)))) sRx <- replicateM(replicateM(mkReg(0)));
  for (Integer s = 0; s < 5; s = s + 1) begin
    rule s_tx (sTx[s] < 4);
      UInt#(8) d = (fromInteger(s) + 1 + sTx[s]) % 5;
      FlitHdr hdr = FlitHdr { dest: d, src: fromInteger(s), vnet: 0, qos: 0, txnId: 0, opcode: 3, rsvd: 0 };
      sEp[s].put.put(Flit { kind: FlitSingle, vc: 0, vnet: 0, qos: 0, payload: {24'h998877, pack(d), packHdr(hdr)} });
      sTx[s] <= sTx[s] + 1;
    endrule
    rule s_rx;
      let f <- sEp[s].get.get;
      FlitHdr hdr = unpackHdr(truncate(f.payload));
      if (hdr.dest != fromInteger(s)) badS[s] <= True;
      sRx[s][hdr.src] <= sRx[s][hdr.src] + 1;
    endrule
  end

  // ---- 4. CMesh Concentrator Cross-Pair Traffic ----
  Vector#(2, Reg#(UInt#(8))) cTx <- replicateM(mkReg(0));
  Vector#(2, Reg#(Bool))     cTxT <- replicateM(mkReg(False));
  Reg#(UInt#(8))             cRxCnt <- mkReg(0);
  Reg#(Bool)                 cRxT   <- mkReg(False);
  for (Integer k = 0; k < 2; k = k + 1) begin
    rule c_tx (cTx[k] < 3);
      UInt#(8) tgt = 1;
      FlitHdr hdr = FlitHdr { dest: tgt, src: fromInteger(k), vnet: 0, qos: fromInteger(k + 1), txnId: 0, opcode: 4'hC, rsvd: 0 };
      if (!cTxT[k]) begin
        cEp[k].put.put(Flit { kind: FlitHead, vc: 0, vnet: 0, qos: fromInteger(k + 1), payload: {24'hC0C0_00, pack(cTx[k]), packHdr(hdr)} });
        cTxT[k] <= True;
      end else begin
        cEp[k].put.put(Flit { kind: FlitTail, vc: 0, vnet: 0, qos: fromInteger(k + 1), payload: 64'hCE11_0000_0000_0001 });
        cTxT[k] <= False;
        cTx[k]  <= cTx[k] + 1;
      end
    endrule
    rule c_tie_rx;
      // Drain unused local endpoints so always_enabled/credits stay happy
      let _ <- cEp[k].get.get;
    endrule
  end

  rule c_tie_2;
    let _ <- cEp[2].get.get;
  endrule

  // Make cEp[3] connect to dest=1 via baseEp=0? Change conc1 baseEp=0 -> k=1 receives dest=1 (cEp[3])!
  rule c_rx_3;
    let f <- cEp[3].get.get;
    if (!cRxT) begin
      if (f.kind != FlitHead) badC <= True;
      cRxT <= True;
    end else begin
      if (f.kind != FlitTail) badC <= True;
      cRxT   <= False;
      cRxCnt <= cRxCnt + 1;
    end
  endrule

  function Bool allDone;
    Bool ok = (cRxCnt == 6);
    for (Integer i = 0; i < 4; i = i + 1)
      if (mRx[i] != 6 || rRx[i] != 4) ok = False;
    for (Integer d = 0; d < 5; d = d + 1)
      for (Integer s = 0; s < 5; s = s + 1)
        if (s != d && sRx[d][s] != 1) ok = False;
    return ok;
  endfunction

  rule finish (allDone);
    Bool anyBad = badC;
    for (Integer i = 0; i < 4; i = i + 1)
      if (badM[i] || badR[i]) anyBad = True;
    for (Integer i = 0; i < 5; i = i + 1)
      if (badS[i]) anyBad = True;
    if (anyBad) begin
      $display("FAILED noc_bench data corruption at cycle %0d", cyc);
      $finish(1);
    end
    $display("PASS noc_bench: BitComplement(Mesh), Tornado(BiRing), AllToAll(Star5,1VC), and Concentrator wormhole suite passed in %0d cycles", cyc);
    $finish(0);
  endrule
endmodule

endpackage
