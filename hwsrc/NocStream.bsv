package NocStream;

import Vector::*;
import FIFOF::*;
import GetPut::*;
import Stream::*;
import Noc::*;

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

endpackage
