package NocStream;

import Vector::*;
import FIFOF::*;
import DReg::*;
import GetPut::*;
import Stream::*;
import Noc::*;
import NocTypes::*;
import NocRouter::*;

interface NocStreamPort#(numeric type dw);
  interface StreamSnk#(dw, 1) snk;
  interface StreamSrc#(dw, 1) src;
endinterface

module mkNocPortToStream#(Put#(Pkt#(dw)) tx, Get#(Pkt#(dw)) rx,
                          UInt#(8) mySrc, UInt#(8) fixedDest)(NocStreamPort#(dw));
  FIFOF#(Pkt#(dw)) txQ <- mkUGSizedFIFOF(2);
  FIFOF#(Pkt#(dw)) rxQ <- mkUGSizedFIFOF(2);

  Wire#(Bool)       inV <- mkDWire(False);
  Wire#(Beat#(dw,1)) inB <- mkDWire(unpack(0));
  Wire#(Bool)       outR <- mkDWire(False);

  rule send_tx (txQ.notEmpty);
    tx.put(txQ.first);
    txQ.deq;
  endrule

  rule recv_rx (rxQ.notFull);
    let p <- rx.get;
    rxQ.enq(p);
  endrule

  rule step_snk (inV && inB.keep == 1 && txQ.notFull);
    txQ.enq(Pkt { dest: fixedDest, src: mySrc, payload: inB.data });
  endrule

  rule step_src (outR && rxQ.notEmpty);
    rxQ.deq;
  endrule

  interface StreamSnk snk;
    method Action beat(Bool v, Beat#(dw, 1) b);
      inV <= v;
      inB <= b;
    endmethod
    method Bool ready = txQ.notFull;
  endinterface

  interface StreamSrc src;
    method Bool valid = rxQ.notEmpty;
    method Beat#(dw, 1) data = Beat { data: rxQ.first.payload, keep: 1, last: True };
    method Action ready(Bool r);
      outR <= r;
    endmethod
  endinterface
endmodule

interface RingVcIfc#(numeric type n, numeric type dw);
  interface Vector#(n, Put#(Pkt#(dw))) inject;
  interface Vector#(n, Get#(Pkt#(dw))) deliver;
endinterface

module mkRingVc(RingVcIfc#(n, dw))
    provisos (Add#(1, _a, n));
  Vector#(n, FIFOF#(Pkt#(dw))) injQ <- replicateM(mkUGSizedFIFOF(2));
  Vector#(n, FIFOF#(Pkt#(dw))) vc0  <- replicateM(mkUGSizedFIFOF(2));
  Vector#(n, FIFOF#(Pkt#(dw))) vc1  <- replicateM(mkUGSizedFIFOF(2));
  Vector#(n, FIFOF#(Pkt#(dw))) delQ <- replicateM(mkUGSizedFIFOF(2));

  Integer nn = valueOf(n);

  rule step;
    Vector#(n, Bool) deqInj = replicate(False);
    Vector#(n, Bool) deqVc0 = replicate(False);
    Vector#(n, Bool) deqVc1 = replicate(False);

    for (Integer i = 0; i < nn; i = i + 1) begin
      Bool delTaken = False;
      if (vc1[i].notEmpty && vc1[i].first.dest == fromInteger(i) && delQ[i].notFull) begin
        delQ[i].enq(vc1[i].first);
        deqVc1[i] = True;
        delTaken = True;
      end else if (vc0[i].notEmpty && vc0[i].first.dest == fromInteger(i) && delQ[i].notFull) begin
        delQ[i].enq(vc0[i].first);
        deqVc0[i] = True;
        delTaken = True;
      end else if (injQ[i].notEmpty && injQ[i].first.dest == fromInteger(i) && delQ[i].notFull) begin
        delQ[i].enq(injQ[i].first);
        deqInj[i] = True;
        delTaken = True;
      end

      Integer prev = (i == 0) ? (nn - 1) : (i - 1);
      if (i == 0) begin
        if (vc0[prev].notEmpty && vc0[prev].first.dest != fromInteger(prev) && vc1[0].notFull) begin
          vc1[0].enq(vc0[prev].first);
          deqVc0[prev] = True;
        end
      end else begin
        if (vc1[prev].notEmpty && vc1[prev].first.dest != fromInteger(prev) && vc1[i].notFull) begin
          vc1[i].enq(vc1[prev].first);
          deqVc1[prev] = True;
        end
      end

      if (i > 0 && vc0[prev].notEmpty && vc0[prev].first.dest != fromInteger(prev) && vc0[i].notFull) begin
        vc0[i].enq(vc0[prev].first);
        deqVc0[prev] = True;
      end else if (injQ[i].notEmpty && injQ[i].first.dest != fromInteger(i) && vc0[i].notFull) begin
        vc0[i].enq(injQ[i].first);
        deqInj[i] = True;
      end
    end

    for (Integer i = 0; i < nn; i = i + 1) begin
      if (deqInj[i]) injQ[i].deq;
      if (deqVc0[i]) vc0[i].deq;
      if (deqVc1[i]) vc1[i].deq;
    end
  endrule

  interface inject  = map(compose(toPut, guarded), injQ);
  interface deliver = map(compose(toGet, guarded), delQ);
endmodule

// Multi-beat wormhole Stream NI framing Beat#(32, 4) packets over FlitTx/FlitRx#(64).
interface WormholeStreamNi;
  interface StreamSnk#(32, 4) snk;
  interface StreamSrc#(32, 4) src;
  interface FlitTx#(64)       nocTx;
  interface FlitRx#(64)       nocRx;
endinterface

module mkWormholeStreamNi#(
    UInt#(8) myId,
    UInt#(8) fixedDest,
    Integer vc,
    Integer vnet,
    UInt#(2) qos,
    Integer bufDepth
  )(WormholeStreamNi);
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;
  if (vc < 0 || vc >= 8 || vnet < 0 || vnet >= 4)
    error("WormholeStreamNi: VC or VNet out of range");

  FlitEp#(8, 64)       ep    <- mkFlitEndpoint(depth);
  FIFOF#(Beat#(32, 4)) txStg <- mkUGSizedFIFOF(depth);
  FIFOF#(Beat#(32, 4)) rxStg <- mkUGSizedFIFOF(depth);

  Reg#(Bool) txInPkt <- mkReg(False);

  Wire#(Bool)          inV  <- mkDWire(False);
  Wire#(Beat#(32, 4))  inB  <- mkDWire(unpack(0));
  Wire#(Bool)          outR <- mkDWire(False);

  rule enq_snk (inV && txStg.notFull);
    txStg.enq(inB);
  endrule

  rule pump_tx (txStg.notEmpty);
    let b = txStg.first;
    txStg.deq;
    FlitKind k = (!txInPkt && b.last) ? FlitSingle : (!txInPkt ? FlitHead : (b.last ? FlitTail : FlitBody));
    Bit#(64) pay = 0;
    if (k == FlitHead || k == FlitSingle) begin
      FlitHdr hdr = FlitHdr {
        dest:   fixedDest,
        src:    myId,
        vnet:   fromInteger(vnet),
        qos:    qos,
        txnId:  6'd0,
        opcode: b.keep,
        rsvd:   2'b00
      };
      pay = {b.data, packHdr(hdr)};
    end else begin
      pay = {28'd0, b.keep, b.data};
    end
    ep.putVc[vc].put(Flit { kind: k, vc: fromInteger(vc), vnet: fromInteger(vnet), qos: qos, payload: pay });
    txInPkt <= !b.last;
  endrule

  rule pull_rx (rxStg.notFull);
    let f <- ep.getVnet[vnet].get;
    Bool isFirst = isHeadFlit(f);
    Bool isLast  = isTailFlit(f);
    FlitHdr hdr  = unpackHdr(truncate(f.payload));
    Bit#(32) d   = isFirst ? f.payload[63:32] : f.payload[31:0];
    Bit#(4) kp   = isFirst ? hdr.opcode : f.payload[35:32];
    rxStg.enq(Beat { data: d, keep: kp, last: isLast });
  endrule

  rule deq_src (outR && rxStg.notEmpty);
    rxStg.deq;
  endrule

  interface StreamSnk snk;
    method Action beat(Bool v, Beat#(32, 4) b);
      inV <= v;
      inB <= b;
    endmethod
    method Bool ready = txStg.notFull;
  endinterface

  interface StreamSrc src;
    method Bool         valid = rxStg.notEmpty;
    method Beat#(32, 4) data  = rxStg.first;
    method Action ready(Bool r);
      outR <= r;
    endmethod
  endinterface

  interface nocTx = ep.nocTx;
  interface nocRx = ep.nocRx;
endmodule

endpackage
