package NocVcRouterTb;

import Vector::*;
import GetPut::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocTopo::*;
import NocRouter::*;

(* synthesize *)
module mkNocVcRouterTb(Empty);
  Torus#(2, 2)  torusTopo = Torus;
  BiRing#(4)    ringTopo  = BiRing;
  Line#(3)      lineTopo  = Line;

  // 1. 2x2 Torus (pipelined links, Matrix arbitration, 2 VCs, depth=2)
  VcNetwork#(4, 2, 64) tNet <- mkVcNetwork(torusTopo, ArbMatrix, 2, True);
  Vector#(4, FlitEp#(2, 64)) tEp <- replicateM(mkFlitEndpoint(2));

  // 2. 4-node BiRing (2 VCs, RR arbitration)
  VcNetwork#(4, 2, 64) rNet <- mkVcNetwork(ringTopo, ArbRR, 2, False);
  Vector#(4, FlitEp#(2, 64)) rEp <- replicateM(mkFlitEndpoint(2));

  // 3. HoL blocking + Stage-B QoS precedence probe over Line(3) (2 VCs, ArbQos, depth=2)
  VcNetwork#(3, 2, 64) pNet <- mkVcNetwork(lineTopo, ArbQos, 2, False);
  FlitEp#(2, 64) pEp0 <- mkFlitEndpoint(2);
  FlitEp#(2, 64) pEp2 <- mkFlitEndpoint(2);

  for (Integer i = 0; i < 4; i = i + 1) begin
    mkConnection(tEp[i].nocTx, tNet.inject[i]);
    mkConnection(tNet.deliver[i], tEp[i].nocRx);
    mkConnection(rEp[i].nocTx, rNet.inject[i]);
    mkConnection(rNet.deliver[i], rEp[i].nocRx);
  end
  mkConnection(pEp0.nocTx, pNet.inject[0]);
  mkConnection(pEp2.nocTx, pNet.inject[2]);
  mkTieOffFlitTx(pNet.deliver[0]);
  mkTieOffFlitTx(pNet.deliver[2]);
  mkTieOffFlitRx(pNet.inject[1]);

  Reg#(UInt#(32)) cyc <- mkReg(0);
  Vector#(4, Reg#(Bool)) badT <- replicateM(mkReg(False));
  Vector#(4, Reg#(Bool)) badR <- replicateM(mkReg(False));
  Reg#(Bool)             badH <- mkReg(False);

  rule tick;
    cyc <= cyc + 1;
    if (cyc > 8000) begin
      $display("FAILED noc_vc_router TIMEOUT at cycle %0d", cyc);
      $finish(1);
    end
  endrule

  // ---- Torus#(2,2) mixed Single + 3-flit Wormhole all-to-all with receiver stall ----
  // Each source s sends 2 packets to each other dest d (k=0..5):
  //   k even -> 1-flit FlitSingle, k odd -> 3-flit Head->Body->Tail
  Vector#(4, Reg#(UInt#(8))) txPktT  <- replicateM(mkReg(0));
  Vector#(4, Reg#(UInt#(2))) txSubT  <- replicateM(mkReg(0));
  Vector#(4, Vector#(4, Reg#(UInt#(8)))) rxGotT  <- replicateM(replicateM(mkReg(0)));
  Vector#(4, Reg#(UInt#(2))) rxStepT <- replicateM(mkReg(0));
  Vector#(4, Reg#(UInt#(8))) rxExpST <- replicateM(mkReg(0));

  for (Integer s = 0; s < 4; s = s + 1) begin
    rule send_t (txPktT[s] < 6);
      UInt#(8) k = txPktT[s];
      UInt#(8) d = (fromInteger(s) + 1 + (k % 3)) % 4;
      UInt#(8) seqN = k / 3;
      Bit#(8) sB = fromInteger(s);
      Bit#(8) dB = pack(d);
      Bit#(8) qB = pack(seqN);
      Bool singleP = (qB[0] == 0);
      FlitHdr hdr = FlitHdr {
        dest: d, src: fromInteger(s), vnet: 0, qos: 1,
        txnId: truncate(pack(seqN)), opcode: 4'hA, rsvd: 2'b00
      };
      Bit#(32) tag = {sB, dB, qB, 8'h55};
      if (singleP) begin
        tEp[s].put.put(Flit {
          kind: FlitSingle, vc: 0, vnet: 0, qos: 1,
          payload: {tag, packHdr(hdr)}
        });
        txPktT[s] <= k + 1;
        txSubT[s] <= 0;
      end else begin
        FlitKind fk = (txSubT[s] == 0) ? FlitHead : ((txSubT[s] == 1) ? FlitBody : FlitTail);
        Bit#(32) low32 = {sB, dB, qB, 6'h0, pack(txSubT[s])};
        Bit#(64) pay = (txSubT[s] == 0) ? {tag, packHdr(hdr)} : {tag, low32};
        tEp[s].put.put(Flit { kind: fk, vc: 0, vnet: 0, qos: 1, payload: pay });
        if (txSubT[s] == 2) begin
          txPktT[s] <= k + 1;
          txSubT[s] <= 0;
        end else begin
          txSubT[s] <= txSubT[s] + 1;
        end
      end
    endrule

    // Node 0 and 3 stall until cycle 120 to force pipelined credit backpressure.
    rule recv_t ((s != 0 && s != 3) || cyc > 120);
      let f <- tEp[s].get.get;
      Bool err = False;
      if (rxStepT[s] == 0) begin
        if (!isHeadFlit(f)) begin
          $display("FAIL torus node %0d expected Head/Single got kind=%0d", s, pack(f.kind));
          err = True;
        end
        FlitHdr hdr = unpackHdr(truncate(f.payload));
        if (hdr.dest != fromInteger(s)) begin
          $display("FAIL torus node %0d got packet for %0d", s, hdr.dest);
          err = True;
        end
        UInt#(8) wantSeq = rxGotT[s][hdr.src];
        Bit#(32) wantTag = {pack(hdr.src), fromInteger(s), pack(wantSeq), 8'h55};
        if (f.payload[63:32] != wantTag) begin
          $display("FAIL torus node %0d from %0d bad head tag %08h != %08h", s, hdr.src, f.payload[63:32], wantTag);
          err = True;
        end
        if (f.kind == FlitSingle) begin
          rxGotT[s][hdr.src] <= wantSeq + 1;
        end else begin
          rxExpST[s] <= hdr.src;
          rxStepT[s] <= 1;
        end
      end else begin
        UInt#(8) ss = rxExpST[s];
        FlitKind wantK = (rxStepT[s] == 1) ? FlitBody : FlitTail;
        if (f.kind != wantK) begin
          $display("FAIL torus node %0d wormhole interleave got=%0d want=%0d", s, pack(f.kind), pack(wantK));
          err = True;
        end
        if (rxStepT[s] == 1) begin
          rxStepT[s] <= 2;
        end else begin
          rxStepT[s] <= 0;
          rxGotT[s][ss] <= rxGotT[s][ss] + 1;
        end
      end
      if (err) badT[s] <= True;
    endrule
  end

  // ---- BiRing#(4) 2-flit wormhole all-to-all ----
  Vector#(4, Reg#(UInt#(8))) txPktR  <- replicateM(mkReg(0));
  Vector#(4, Reg#(Bool))     txTailR <- replicateM(mkReg(False));
  Vector#(4, Vector#(4, Reg#(UInt#(8)))) rxGotR <- replicateM(replicateM(mkReg(0)));
  Vector#(4, Reg#(Bool))     rxTailR <- replicateM(mkReg(False));
  Vector#(4, Reg#(UInt#(8))) rxExpSR <- replicateM(mkReg(0));

  for (Integer s = 0; s < 4; s = s + 1) begin
    rule send_r (txPktR[s] < 3);
      UInt#(8) d = (fromInteger(s) + 1 + txPktR[s]) % 4;
      FlitHdr hdr = FlitHdr {
        dest: d, src: fromInteger(s), vnet: 0, qos: 1,
        txnId: truncate(pack(txPktR[s])), opcode: 4'h5, rsvd: 2'b00
      };
      if (!txTailR[s]) begin
        rEp[s].put.put(Flit {
          kind: FlitHead, vc: 0, vnet: 0, qos: 1,
          payload: {fromInteger(s) ^ {24'd0, pack(d)}, packHdr(hdr)}
        });
        txTailR[s] <= True;
      end else begin
        rEp[s].put.put(Flit {
          kind: FlitTail, vc: 0, vnet: 0, qos: 1,
          payload: 64'hDEADBEEF_00001234 + fromInteger(s)
        });
        txTailR[s] <= False;
        txPktR[s]  <= txPktR[s] + 1;
      end
    endrule

    rule recv_r;
      let f <- rEp[s].get.get;
      Bool err = False;
      if (!rxTailR[s]) begin
        if (f.kind != FlitHead) err = True;
        FlitHdr hdr = unpackHdr(truncate(f.payload));
        if (hdr.dest != fromInteger(s)) err = True;
        rxExpSR[s] <= hdr.src;
        rxTailR[s] <= True;
      end else begin
        if (f.kind != FlitTail) err = True;
        if (f.payload != (64'hDEADBEEF_00001234 + zeroExtend(pack(rxExpSR[s])))) err = True;
        rxGotR[s][rxExpSR[s]] <= rxGotR[s][rxExpSR[s]] + 1;
        rxTailR[s] <= False;
      end
      if (err) badR[s] <= True;
    endrule
  end

  // ---- HoL Blocking Immunity + QoS Precedence Probe on Line(3) ----
  // Node 1 RX holds VC0 credits while letting VC1 flow, then stalls VC0 at router 1 while node 0 (QosLow) & node 2 (QosRt) contend.
  Reg#(UInt#(8)) holState     <- mkReg(0);
  Reg#(Bool)     qos2Sent     <- mkReg(False);
  Reg#(UInt#(8)) vc0Cnt       <- mkReg(0);
  Reg#(UInt#(8)) vc1Cnt       <- mkReg(0);
  Reg#(Bool)     vc1BeforeVc0 <- mkReg(False);
  Reg#(Bool)     qosRtFirst   <- mkReg(False);
  Reg#(Bool)     qosSeenRt    <- mkReg(False);
  Reg#(Bool)     qosDone      <- mkReg(False);
  Reg#(Bool)     pCredOut     <- mkReg(False);
  Reg#(UInt#(4)) pCredVcOut   <- mkReg(0);
  Wire#(Bool)     pRxVW       <- mkDWire(False);
  Wire#(Flit#(64)) pRxFW      <- mkDWire(unpack(0));

  rule conn_p1_rx;
    pRxVW <= pNet.deliver[1].valid;
    pRxFW <= pNet.deliver[1].flit;
  endrule
  rule conn_p1_cred;
    pNet.deliver[1].credit(pCredOut, pCredVcOut);
  endrule

  // Phase 0: Node 0 sends 4 VC0 flits (2 fit in downstream credits, 2 backpressure inside router 1).
  // Phase 1 (cyc > 40): Node 0 sends 1 VC1 (QosRt) flit -> overtakes blocked VC0!
  // Phase 2 (cyc == 92, 96): Receiver emits exact 2 VC0 credits -> drains flits 2 & 3 leaving router 1 credits=0!
  // Phase 3 (cyc == 120): Node 0 sends QosLow (0xC0000001) and Node 2 sends QosRt (0xD0000001) to node 1 on vc0 -> both block on Stage B!
  // Phase 4 (cyc == 150, 155): Receiver returns 1 credit each -> Node 1 Stage B MUST pick QosRt (Node 2) first!
  rule drive_hol_tx;
    if (holState < 4) begin
      FlitHdr h0 = FlitHdr { dest: 1, src: 0, vnet: 0, qos: 0, txnId: truncate(pack(holState)), opcode: 4'h1, rsvd: 0 };
      pEp0.putVc[0].put(Flit { kind: FlitSingle, vc: 0, vnet: 0, qos: 0, payload: {32'hA000_0000 + zeroExtend(pack(holState)), packHdr(h0)} });
      holState <= holState + 1;
    end else if (holState == 4 && cyc > 40) begin
      FlitHdr h1 = FlitHdr { dest: 1, src: 0, vnet: 1, qos: 3, txnId: 0, opcode: 4'h2, rsvd: 0 };
      pEp0.putVc[1].put(Flit { kind: FlitSingle, vc: 1, vnet: 1, qos: 3, payload: {32'hB100_0001, packHdr(h1)} });
      holState <= 5;
    end else if (holState == 5 && cyc == 120) begin
      FlitHdr hl = FlitHdr { dest: 1, src: 0, vnet: 0, qos: 0, txnId: 9, opcode: 4'h3, rsvd: 0 };
      pEp0.putVc[0].put(Flit { kind: FlitSingle, vc: 0, vnet: 0, qos: 0, payload: {32'hC000_0001, packHdr(hl)} });
      holState <= 6;
    end
  endrule

  rule drive_qos_node2 (!qos2Sent && cyc == 120);
    FlitHdr hr = FlitHdr { dest: 1, src: 2, vnet: 0, qos: 3, txnId: 10, opcode: 4'h4, rsvd: 0 };
    pEp2.putVc[0].put(Flit { kind: FlitSingle, vc: 0, vnet: 0, qos: 3, payload: {32'hD000_0001, packHdr(hr)} });
    qos2Sent <= True;
  endrule

  rule recv_p1;
    Bool sendCred = False;
    UInt#(4) sendVc = 0;
    if (pRxVW) begin
      if (pRxFW.vc == 1) begin
        sendCred = True;
        sendVc   = 1;
        if (pRxFW.payload[63:32] == 32'hB100_0001) begin
          vc1Cnt <= vc1Cnt + 1;
          if (vc0Cnt < 4) vc1BeforeVc0 <= True;
        end
      end else begin
        if (pRxFW.payload[63:32] == 32'hD000_0001) begin
          qosSeenRt <= True;
          qosRtFirst <= True;
        end else if (pRxFW.payload[63:32] == 32'hC000_0001) begin
          if (!qosSeenRt) badH <= True;
          qosDone <= True;
        end else begin
          vc0Cnt <= vc0Cnt + 1;
        end
      end
    end else if (cyc == 92 || cyc == 96 || cyc == 150 || cyc == 155) begin
      sendCred = True;
      sendVc   = 0;
    end
    pCredOut   <= sendCred;
    pCredVcOut <= sendVc;
  endrule

  function Bool torusDone;
    Bool ok = True;
    for (Integer d = 0; d < 4; d = d + 1)
      for (Integer s = 0; s < 4; s = s + 1)
        if (s != d && (rxGotT[d][s] != 2 || rxGotR[d][s] != 1)) ok = False;
    return ok;
  endfunction

  rule finish (torusDone && vc0Cnt == 4 && vc1Cnt == 1 && qosDone);
    Bool anyBad = badH;
    for (Integer i = 0; i < 4; i = i + 1)
      if (badT[i] || badR[i]) anyBad = True;
    Bool statsOk = (tNet.stats[0].txFlits > 0) && (pNet.stats[1].credBlocked > 0);
    if (anyBad || !vc1BeforeVc0 || !qosRtFirst || !statsOk) begin
      $display("FAILED noc_vc_router bad=%0d hol=%0d qos=%0d statsOk=%0d tx=%0d cb=%0d",
               anyBad, vc1BeforeVc0, qosRtFirst, statsOk, tNet.stats[0].txFlits, pNet.stats[1].credBlocked);
      $finish(1);
    end
    $display("PASS noc_vc_router: Torus(2x2,pipelined,Matrix), BiRing(4,2VC), HoL-bypass, QoS-Rt, and stats verified in %0d cycles", cyc);
    $finish(0);
  endrule
endmodule

endpackage
