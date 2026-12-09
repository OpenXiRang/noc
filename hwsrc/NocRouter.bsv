package NocRouter;

import Vector::*;
import FIFOF::*;
import GetPut::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocArb::*;
import NocTopo::*;

// Credit-based link contract: transmitter decrements credits on launch, receiver returns 1 credit on dequeue.
interface FlitTx#(numeric type fw);
  (* always_ready *) method Bool valid;
  (* always_ready *) method Flit#(fw) flit;
  (* always_ready, always_enabled *) method Action credit(Bool v, UInt#(4) vc);
endinterface

interface FlitRx#(numeric type fw);
  (* always_ready, always_enabled *) method Action send(Bool v, Flit#(fw) f);
  (* always_ready *) method Bool creditValid;
  (* always_ready *) method UInt#(4) creditVc;
endinterface

instance Connectable#(FlitTx#(fw), FlitRx#(fw));
  module mkConnection#(FlitTx#(fw) tx, FlitRx#(fw) rx)(Empty);
    rule fwd_flit;
      rx.send(tx.valid, tx.flit);
    endrule
    rule fwd_credit;
      tx.credit(rx.creditValid, rx.creditVc);
    endrule
  endmodule
endinstance

instance Connectable#(FlitRx#(fw), FlitTx#(fw));
  module mkConnection#(FlitRx#(fw) rx, FlitTx#(fw) tx)(Empty);
    mkConnection(tx, rx);
  endmodule
endinstance

interface FlitPipe#(numeric type fw);
  interface FlitRx#(fw) snk;
  interface FlitTx#(fw) src;
endinterface

// 1-cycle registered pipeline repeater conserving both forward flits and backward credits.
module mkFlitPipelineLink(FlitPipe#(fw))
    provisos (Bits#(Flit#(fw), _flitSz));
  Reg#(Bool)      fwdV  <- mkReg(False);
  Reg#(Flit#(fw)) fwdF  <- mkReg(unpack(0));
  Reg#(Bool)      bwdV  <- mkReg(False);
  Reg#(UInt#(4))  bwdVc <- mkReg(0);

  interface FlitRx snk;
    method Action send(Bool v, Flit#(fw) f);
      fwdV <= v;
      fwdF <= f;
    endmethod
    method Bool     creditValid = bwdV;
    method UInt#(4) creditVc    = bwdVc;
  endinterface

  interface FlitTx src;
    method Bool      valid = fwdV;
    method Flit#(fw) flit  = fwdF;
    method Action credit(Bool v, UInt#(4) vc);
      bwdV  <= v;
      bwdVc <= vc;
    endmethod
  endinterface
endmodule

interface VcRouter#(numeric type nVc, numeric type fw);
  interface Vector#(5, FlitRx#(fw)) inp;
  interface Vector#(5, FlitTx#(fw)) outp;
  (* always_ready *) method RouterStats stats;
endinterface

// Credit-based wormhole multi-VC router parameterized by VcTopology, ArbPolicy, and buffer depth.
module mkVcRouter#(t topo, Integer here, ArbPolicy arb, Integer bufDepth)(VcRouter#(nVc, fw))
    provisos (
      VcTopology#(t),
      Add#(1, _a, nVc),
      Add#(32, _b, fw),
      Log#(nVc, vcw),
      Add#(vcw, 1, vcw1),
      Add#(_vcPad, vcw, 4),
      Bits#(Flit#(fw), _flitSz)
    );
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;

  if (valueOf(nVc) < minVcs(topo))
    error("VcRouter: topology requires at least " + integerToString(minVcs(topo))
          + " VCs, configured with " + integerToString(valueOf(nVc)));

  Vector#(5, Vector#(nVc, FIFOF#(Flit#(fw)))) inBuf <- replicateM(replicateM(mkUGSizedFIFOF(depth)));
  Vector#(5, Vector#(nVc, Reg#(UInt#(8)))) credits <- replicateM(replicateM(mkReg(fromInteger(depth))));

  // Wormhole locks: outVcOwner guards output (o, ovc); inVcRoute latches (outPort, outVc) after head flit.
  Vector#(5, Vector#(nVc, Reg#(Maybe#(Tuple2#(UInt#(3), UInt#(4)))))) outVcOwner <- replicateM(replicateM(mkReg(tagged Invalid)));
  Vector#(5, Vector#(nVc, Reg#(Maybe#(Tuple2#(UInt#(3), UInt#(4)))))) inVcRoute  <- replicateM(replicateM(mkReg(tagged Invalid)));

  Vector#(5, Reg#(Bool))      txValidR     <- replicateM(mkReg(False));
  Vector#(5, Reg#(Flit#(fw))) txFlitR      <- replicateM(mkReg(unpack(0)));
  Vector#(5, Reg#(Bool))      rxCredValidR <- replicateM(mkReg(False));
  Vector#(5, Reg#(UInt#(4)))  rxCredVcR    <- replicateM(mkReg(0));

  Vector#(5, Reg#(UInt#(vcw))) inTurn  <- replicateM(mkReg(0));
  Vector#(5, Reg#(UInt#(3)))   outTurn <- replicateM(mkReg(0));
  Vector#(5, Reg#(Vector#(5, Bit#(5)))) outMat <- replicateM(mkReg(initMatrix));

  Reg#(UInt#(32)) txFlitsR     <- mkReg(0);
  Reg#(UInt#(32)) stallCyclesR <- mkReg(0);
  Reg#(UInt#(32)) credBlockedR <- mkReg(0);

  Vector#(5, Wire#(Bool))      rxValidW     <- replicateM(mkDWire(False));
  Vector#(5, Wire#(Flit#(fw))) rxFlitW      <- replicateM(mkDWire(unpack(0)));
  Vector#(5, Wire#(Bool))      txCredValidW <- replicateM(mkDWire(False));
  Vector#(5, Wire#(UInt#(4)))  txCredVcW    <- replicateM(mkDWire(0));

  function Tuple2#(UInt#(3), UInt#(4)) routeStatic(Integer inP, Integer inVc, UInt#(8) dest);
    Dir inDir = unpack(fromInteger(inP));
    Tuple2#(Dir, UInt#(4)) res = tuple2(Local, fromInteger(inVc));
    Integer nNodes = nodes(topo);
    for (Integer d = 0; d < nNodes; d = d + 1) begin
      if (dest == fromInteger(d))
        res = vcStep(topo, here, d, inDir, fromInteger(inVc));
    end
    UInt#(4) ovc = (tpl_2(res) < fromInteger(valueOf(nVc))) ? tpl_2(res) : fromInteger(inVc);
    return tuple2(dirOf(tpl_1(res)), ovc);
  endfunction

  for (Integer i = 0; i < 5; i = i + 1)
    for (Integer iv = 0; iv < valueOf(nVc); iv = iv + 1)
      rule rx_enq (rxValidW[i] && rxFlitW[i].vc == fromInteger(iv) && inBuf[i][iv].notFull);
        inBuf[i][iv].enq(rxFlitW[i]);
      endrule

  rule switch;
    Vector#(5, Vector#(nVc, UInt#(8))) credSnap = newVector;
    Vector#(5, Vector#(nVc, Maybe#(Tuple2#(UInt#(3), UInt#(4))))) ownerSnap = newVector;
    Vector#(5, Vector#(nVc, Bool)) bufNotEmpty = newVector;
    Vector#(5, Vector#(nVc, Flit#(fw))) bufHead = newVector;
    for (Integer k = 0; k < 5; k = k + 1)
      for (Integer kv = 0; kv < valueOf(nVc); kv = kv + 1) begin
        credSnap[k][kv]    = credits[k][kv];
        ownerSnap[k][kv]   = outVcOwner[k][kv];
        bufNotEmpty[k][kv] = inBuf[k][kv].notEmpty;
        bufHead[k][kv]     = inBuf[k][kv].first;
      end

    Vector#(5, Vector#(nVc, UInt#(3))) tgtOutP = replicate(replicate(0));
    Vector#(5, Vector#(nVc, UInt#(4))) tgtOutVc = replicate(replicate(0));
    Vector#(5, Vector#(nVc, Bool)) eligMat = replicate(replicate(False));
    Bool anyWaiting = False;
    Bool anyCredWait = False;

    for (Integer i = 0; i < 5; i = i + 1) begin
      for (Integer iv = 0; iv < valueOf(nVc); iv = iv + 1) begin
        Bool hasF = bufNotEmpty[i][iv];
        Flit#(fw) f = bufHead[i][iv];
        Bool headKind = isHeadFlit(f);
        Tuple2#(UInt#(3), UInt#(4)) rt = tuple2(0, 0);
        Bool routeOk = False;
        if (headKind) begin
          FlitHdr hdr = unpackHdr(truncate(f.payload));
          rt = routeStatic(i, iv, hdr.dest);
          routeOk = True;
        end else if (inVcRoute[i][iv] matches tagged Valid .saved) begin
          rt = saved;
          routeOk = True;
        end

        UInt#(3) op = tpl_1(rt);
        UInt#(4) ov = tpl_2(rt);
        tgtOutP[i][iv]  = op;
        tgtOutVc[i][iv] = ov;

        UInt#(vcw) ovIdx = truncate(ov);
        UInt#(8) credAvail = select(select(credSnap, op), ovIdx);
        Bool ownerFree = False;
        Bool ownerMine = False;
        case (select(select(ownerSnap, op), ovIdx)) matches
          tagged Invalid: ownerFree = True;
          tagged Valid .pair:
            ownerMine = (tpl_1(pair) == fromInteger(i) && tpl_2(pair) == fromInteger(iv));
        endcase

        Bool lockOk = headKind ? ownerFree : ownerMine;
        Bool credOk = (credAvail > 0);
        if (hasF) begin
          anyWaiting = True;
          if (routeOk && lockOk && !credOk)
            anyCredWait = True;
        end
        eligMat[i][iv] = hasF && routeOk && lockOk && credOk;
      end
    end

    // Stage A: per-input VC allocation eliminates cross-VC head-of-line blocking.
    Vector#(5, Bool)       inHasCand  = replicate(False);
    Vector#(5, UInt#(vcw)) inCandVc   = replicate(0);
    Vector#(5, UInt#(4))   inCandVc4  = replicate(0);
    Vector#(5, UInt#(3))   inCandOutP = replicate(0);
    Vector#(5, UInt#(4))   inCandOutV = replicate(0);
    Vector#(5, UInt#(2))   inCandQos  = replicate(0);
    Vector#(5, Flit#(fw))  inCandFlit = replicate(unpack(0));

    for (Integer i = 0; i < 5; i = i + 1) begin
      Vector#(nVc, Bool) reqVcs = newVector;
      Vector#(nVc, UInt#(2)) qosVcs = newVector;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
        reqVcs[v] = eligMat[i][v];
        qosVcs[v] = bufHead[i][v].qos;
      end
      Maybe#(UInt#(vcw)) pA = tagged Invalid;
      if (valueOf(nVc) == 1) begin
        if (reqVcs[0]) pA = tagged Valid 0;
      end else begin
        pA = (arb == ArbQos) ? qosPick(reqVcs, qosVcs, inTurn[i]) : rrPick(reqVcs, inTurn[i]);
      end
      if (pA matches tagged Valid .vSel) begin
        inHasCand[i] = True;
        inCandVc[i]  = vSel;
        inCandVc4[i] = zeroExtend(vSel);
        inCandOutP[i] = select(tgtOutP[i], vSel);
        inCandOutV[i] = select(tgtOutVc[i], vSel);
        inCandFlit[i] = select(bufHead[i], vSel);
        inCandQos[i]  = inCandFlit[i].qos;
      end
    end

    // Stage B: per-output switch allocation using selected policy.
    Vector#(5, Maybe#(UInt#(3))) pickB = replicate(tagged Invalid);
    for (Integer o = 0; o < 5; o = o + 1) begin
      Vector#(5, Bool) reqIns = newVector;
      Vector#(5, UInt#(2)) qosIns = newVector;
      for (Integer i = 0; i < 5; i = i + 1) begin
        reqIns[i] = inHasCand[i] && (inCandOutP[i] == fromInteger(o));
        qosIns[i] = inCandQos[i];
      end
      if (arb == ArbMatrix)
        pickB[o] = matrixPick(reqIns, outMat[o]);
      else if (arb == ArbQos)
        pickB[o] = qosPick(reqIns, qosIns, outTurn[o]);
      else
        pickB[o] = rrPick(reqIns, outTurn[o]);
    end

    Vector#(5, Bool) inWon = replicate(False);
    Vector#(5, UInt#(vcw)) inWonVc = replicate(0);
    Vector#(5, UInt#(4)) inWonVc4 = replicate(0);
    UInt#(32) txCntThisCycle = 0;

    for (Integer o = 0; o < 5; o = o + 1) begin
      if (pickB[o] matches tagged Valid .wi) begin
        Flit#(fw) wf = unpack(0);
        UInt#(4) wOutV = 0;
        UInt#(vcw) wSrcVc = 0;
        UInt#(4) wSrcVc4 = 0;
        for (Integer i = 0; i < 5; i = i + 1)
          if (wi == fromInteger(i)) begin
            wf      = inCandFlit[i];
            wOutV   = inCandOutV[i];
            wSrcVc  = inCandVc[i];
            wSrcVc4 = inCandVc4[i];
            inWon[i]    = True;
            inWonVc[i]  = wSrcVc;
            inWonVc4[i] = wSrcVc4;
          end
        wf.vc = wOutV;
        txValidR[o] <= True;
        txFlitR[o]  <= wf;
        txCntThisCycle = txCntThisCycle + 1;

        if (arb == ArbMatrix)
          outMat[o] <= matrixUpdate(outMat[o], wi);
        else
          outTurn[o] <= wrapMod(zeroExtend(wi) + 1, 5);

        for (Integer ov = 0; ov < valueOf(nVc); ov = ov + 1)
          if (wOutV == fromInteger(ov)) begin
            if (wf.kind == FlitHead) begin
              outVcOwner[o][ov] <= tagged Valid tuple2(wi, wSrcVc4);
            end else if (wf.kind == FlitTail) begin
              outVcOwner[o][ov] <= tagged Invalid;
            end
          end
      end else begin
        txValidR[o] <= False;
      end
    end

    for (Integer i = 0; i < 5; i = i + 1) begin
      if (inWon[i]) begin
        rxCredValidR[i] <= True;
        rxCredVcR[i]    <= inWonVc4[i];
        if (valueOf(nVc) > 1)
          inTurn[i] <= wrapMod(zeroExtend(inWonVc[i]) + 1, valueOf(nVc));
        for (Integer iv = 0; iv < valueOf(nVc); iv = iv + 1)
          if (inWonVc4[i] == fromInteger(iv)) begin
            Flit#(fw) df = inBuf[i][iv].first;
            inBuf[i][iv].deq;
            if (df.kind == FlitHead)
              inVcRoute[i][iv] <= tagged Valid tuple2(tgtOutP[i][iv], tgtOutVc[i][iv]);
            else if (df.kind == FlitTail)
              inVcRoute[i][iv] <= tagged Invalid;
          end
      end else begin
        rxCredValidR[i] <= False;
      end
    end

    for (Integer o = 0; o < 5; o = o + 1) begin
      for (Integer ov = 0; ov < valueOf(nVc); ov = ov + 1) begin
        Bool dec = False;
        if (pickB[o] matches tagged Valid .wi) begin
          UInt#(4) wOv = 0;
          for (Integer i = 0; i < 5; i = i + 1)
            if (wi == fromInteger(i)) wOv = inCandOutV[i];
          if (wOv == fromInteger(ov)) dec = True;
        end
        Bool inc = txCredValidW[o] && (txCredVcW[o] == fromInteger(ov));
        if (dec && !inc)
          credits[o][ov] <= credits[o][ov] - 1;
        else if (!dec && inc)
          credits[o][ov] <= credits[o][ov] + 1;
      end
    end

    txFlitsR <= txFlitsR + txCntThisCycle;
    if (anyWaiting && txCntThisCycle == 0)
      stallCyclesR <= stallCyclesR + 1;
    if (anyCredWait)
      credBlockedR <= credBlockedR + 1;
  endrule

  Vector#(5, FlitRx#(fw)) rxVec = newVector;
  Vector#(5, FlitTx#(fw)) txVec = newVector;
  for (Integer k = 0; k < 5; k = k + 1) begin
    rxVec[k] = (interface FlitRx;
      method Action send(Bool v, Flit#(fw) f);
        rxValidW[k] <= v;
        rxFlitW[k]  <= f;
      endmethod
      method Bool     creditValid = rxCredValidR[k];
      method UInt#(4) creditVc    = rxCredVcR[k];
    endinterface);
    txVec[k] = (interface FlitTx;
      method Bool      valid = txValidR[k];
      method Flit#(fw) flit  = txFlitR[k];
      method Action credit(Bool v, UInt#(4) vc);
        txCredValidW[k] <= v;
        txCredVcW[k]    <= vc;
      endmethod
    endinterface);
  end

  interface inp   = rxVec;
  interface outp  = txVec;
  method RouterStats stats = RouterStats {
    txFlits:     txFlitsR,
    stallCycles: stallCyclesR,
    credBlocked: credBlockedR
  };
endmodule

interface VcNetwork#(numeric type n, numeric type nVc, numeric type fw);
  interface Vector#(n, FlitRx#(fw))  inject;
  interface Vector#(n, FlitTx#(fw))  deliver;
  interface Vector#(n, RouterStats)  stats;
endinterface

module mkVcNetwork#(t topo, ArbPolicy arb, Integer bufDepth, Bool pipelined)(VcNetwork#(n, nVc, fw))
    provisos (
      VcTopology#(t),
      Add#(1, _a, nVc),
      Add#(32, _b, fw),
      Log#(nVc, vcw),
      Add#(vcw, 1, vcw1),
      Add#(_vcPad, vcw, 4),
      Bits#(Flit#(fw), _flitSz)
    );
  Integer count = valueOf(n);
  if (nodes(topo) != count)
    error("VcNetwork: topology has " + integerToString(nodes(topo))
          + " nodes, declared with " + integerToString(count));

  module mkNode#(Integer idx)(VcRouter#(nVc, fw));
    let r <- mkVcRouter(topo, idx, arb, bufDepth);
    return r;
  endmodule
  Vector#(n, VcRouter#(nVc, fw)) rs <- genWithM(mkNode);

  function Dir dirFromInt(Integer idx);
    if (idx == 0) return North;
    else if (idx == 1) return East;
    else if (idx == 2) return South;
    else return West;
  endfunction

  for (Integer i = 0; i < count; i = i + 1) begin
    for (Integer di = 0; di < 4; di = di + 1) begin
      Dir d = dirFromInt(di);
      if (neighbour(topo, i, d) matches tagged Valid .j) begin
        Integer op = dirIndex(d);
        Integer ip = dirIndex(opposite(d));
        if (pipelined) begin
          FlitPipe#(fw) pipe <- mkFlitPipelineLink;
          mkConnection(rs[i].outp[op], pipe.snk);
          mkConnection(pipe.src, rs[j].inp[ip]);
        end else begin
          mkConnection(rs[i].outp[op], rs[j].inp[ip]);
        end
      end
    end
  end

  function FlitRx#(fw) getIn(VcRouter#(nVc, fw) r) = r.inp[0];
  function FlitTx#(fw) getOut(VcRouter#(nVc, fw) r) = r.outp[0];
  function RouterStats getSt(VcRouter#(nVc, fw) r) = r.stats;

  interface inject  = map(getIn, rs);
  interface deliver = map(getOut, rs);
  interface stats   = map(getSt, rs);
endmodule

// Credit-managed NI endpoint: separates per-VC RX queues so virtual networks never head-of-line block.
interface FlitEp#(numeric type nVc, numeric type fw);
  interface Put#(Flit#(fw))                 put;
  interface Get#(Flit#(fw))                 get;
  interface Vector#(nVc, Put#(Flit#(fw)))   putVc;
  interface Vector#(nVc, Get#(Flit#(fw)))   getVc;
  interface Vector#(4, Get#(Flit#(fw)))     getVnet;
  interface FlitTx#(fw)                     nocTx;
  interface FlitRx#(fw)                     nocRx;
endinterface

module mkFlitEndpoint#(Integer bufDepth)(FlitEp#(nVc, fw))
    provisos (Add#(1, _a, nVc), Log#(nVc, vcw), Add#(vcw, 1, vcw1), Add#(_vcPad, vcw, 4), Bits#(Flit#(fw), _flitSz));
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;

  Vector#(nVc, FIFOF#(Flit#(fw))) txQ <- replicateM(mkUGSizedFIFOF(depth));
  Vector#(nVc, FIFOF#(Flit#(fw))) rxQ <- replicateM(mkUGSizedFIFOF(depth));
  Vector#(nVc, Reg#(UInt#(8)))    credits <- replicateM(mkReg(fromInteger(depth)));
  Vector#(nVc, Reg#(UInt#(8)))    rxPendCred <- replicateM(mkReg(0));
  Reg#(Maybe#(UInt#(vcw)))         rxAnyLock  <- mkReg(tagged Invalid);
  Vector#(4, Reg#(Maybe#(UInt#(vcw)))) rxVnetLock <- replicateM(mkReg(tagged Invalid));
  Vector#(4, Reg#(UInt#(vcw)))    rxVnetTurn <- replicateM(mkReg(0));

  Reg#(Bool)       txValidR  <- mkReg(False);
  Reg#(Flit#(fw))  txFlitR   <- mkReg(unpack(0));
  Reg#(Bool)       rxCredVR  <- mkReg(False);
  Reg#(UInt#(4))   rxCredVcR <- mkReg(0);
  Reg#(UInt#(vcw)) txTurn    <- mkReg(0);
  Reg#(UInt#(vcw)) rxTurn    <- mkReg(0);
  Reg#(UInt#(vcw)) credTurn  <- mkReg(0);

  Wire#(Bool)      rxValidW <- mkDWire(False);
  Wire#(Flit#(fw)) rxFlitW  <- mkDWire(unpack(0));
  Wire#(Bool)      credInW  <- mkDWire(False);
  Wire#(UInt#(4))  credVcW  <- mkDWire(0);
  Vector#(nVc, Wire#(Bool)) deqRxW <- replicateM(mkDWire(False));

  for (Integer v = 0; v < valueOf(nVc); v = v + 1)
    rule rx_enq (rxValidW && rxFlitW.vc == fromInteger(v) && rxQ[v].notFull);
      rxQ[v].enq(rxFlitW);
    endrule

  rule step;
    Vector#(nVc, Bool) txElig = newVector;
    for (Integer v = 0; v < valueOf(nVc); v = v + 1)
      txElig[v] = txQ[v].notEmpty && (credits[v] > 0);

    Maybe#(UInt#(vcw)) selTx = tagged Invalid;
    if (valueOf(nVc) == 1) begin
      if (txElig[0]) selTx = tagged Valid 0;
    end else begin
      selTx = rrPick(txElig, txTurn);
    end

    if (selTx matches tagged Valid .sv) begin
      Flit#(fw) tf = unpack(0);
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (sv == fromInteger(v)) begin
          tf = txQ[v].first;
          txQ[v].deq;
        end
      tf.vc = zeroExtend(sv);
      txValidR <= True;
      txFlitR  <= tf;
      if (valueOf(nVc) > 1)
        txTurn <= wrapMod(zeroExtend(sv) + 1, valueOf(nVc));
    end else begin
      txValidR <= False;
    end

    for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
      Bool dec = (selTx == tagged Valid fromInteger(v));
      Bool inc = credInW && (credVcW == fromInteger(v));
      if (dec && !inc) credits[v] <= credits[v] - 1;
      else if (!dec && inc) credits[v] <= credits[v] + 1;
    end

    // Accumulate per-VC dequeues so simultaneous multi-VC gets never drop credit returns.
    Vector#(nVc, Bool) credReq = newVector;
    for (Integer v = 0; v < valueOf(nVc); v = v + 1)
      credReq[v] = (rxPendCred[v] > 0) || deqRxW[v];

    Maybe#(UInt#(vcw)) selCred = tagged Invalid;
    if (valueOf(nVc) == 1) begin
      if (credReq[0]) selCred = tagged Valid 0;
    end else begin
      selCred = rrPick(credReq, credTurn);
    end

    if (selCred matches tagged Valid .cv) begin
      rxCredVR  <= True;
      rxCredVcR <= zeroExtend(cv);
      if (valueOf(nVc) > 1)
        credTurn <= wrapMod(zeroExtend(cv) + 1, valueOf(nVc));
    end else begin
      rxCredVR <= False;
    end

    for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
      Bool addC = deqRxW[v];
      Bool subC = (selCred == tagged Valid fromInteger(v));
      if (addC && !subC) rxPendCred[v] <= rxPendCred[v] + 1;
      else if (!addC && subC) rxPendCred[v] <= rxPendCred[v] - 1;
    end
  endrule

  Vector#(nVc, Put#(Flit#(fw))) vcPuts = newVector;
  Vector#(nVc, Get#(Flit#(fw))) vcGets = newVector;
  for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
    vcPuts[v] = (interface Put;
      method Action put(Flit#(fw) f) if (txQ[v].notFull);
        txQ[v].enq(f);
      endmethod
    endinterface);
    vcGets[v] = (interface Get;
      method ActionValue#(Flit#(fw)) get() if (rxQ[v].notEmpty);
        rxQ[v].deq;
        deqRxW[v] <= True;
        return rxQ[v].first;
      endmethod
    endinterface);
  end

  function Bool anyRxNotEmpty();
    Bool e = False;
    for (Integer v = 0; v < valueOf(nVc); v = v + 1)
      if (rxQ[v].notEmpty) e = True;
    return e;
  endfunction

  function Bool allTxNotFull();
    Bool f = True;
    for (Integer v = 0; v < valueOf(nVc); v = v + 1)
      if (!txQ[v].notFull) f = False;
    return f;
  endfunction

  function Maybe#(UInt#(vcw)) pickAnyVc();
    if (rxAnyLock matches tagged Valid .lv) begin
      Bool ok = False;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (lv == fromInteger(v) && rxQ[v].notEmpty) ok = True;
      return ok ? tagged Valid lv : tagged Invalid;
    end else begin
      Vector#(nVc, Bool) rqs = newVector;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1) rqs[v] = rxQ[v].notEmpty;
      if (valueOf(nVc) == 1)
        return rqs[0] ? tagged Valid 0 : tagged Invalid;
      else
        return rrPick(rqs, rxTurn);
    end
  endfunction

  function Maybe#(UInt#(vcw)) pickVnetVc(Integer vn);
    if (rxVnetLock[vn] matches tagged Valid .lv) begin
      Bool ok = False;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (lv == fromInteger(v) && rxQ[v].notEmpty) ok = True;
      return ok ? tagged Valid lv : tagged Invalid;
    end else begin
      Vector#(nVc, Bool) rqs = newVector;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        rqs[v] = rxQ[v].notEmpty && (rxQ[v].first.vnet == fromInteger(vn));
      if (valueOf(nVc) == 1)
        return rqs[0] ? tagged Valid 0 : tagged Invalid;
      else
        return rrPick(rqs, rxVnetTurn[vn]);
    end
  endfunction

  Vector#(4, Get#(Flit#(fw))) vnetGets = newVector;
  for (Integer vn = 0; vn < 4; vn = vn + 1)
    vnetGets[vn] = (interface Get;
      method ActionValue#(Flit#(fw)) get() if (isValid(pickVnetVc(vn)));
        UInt#(vcw) win = fromMaybe(0, pickVnetVc(vn));
        Flit#(fw) out = unpack(0);
        for (Integer v = 0; v < valueOf(nVc); v = v + 1)
          if (win == fromInteger(v)) begin
            out = rxQ[v].first;
            rxQ[v].deq;
            deqRxW[v] <= True;
          end
        if (out.kind == FlitHead)
          rxVnetLock[vn] <= tagged Valid win;
        else if (out.kind == FlitTail)
          rxVnetLock[vn] <= tagged Invalid;
        if (valueOf(nVc) > 1 && out.kind != FlitBody && out.kind != FlitHead)
          rxVnetTurn[vn] <= wrapMod(zeroExtend(win) + 1, valueOf(nVc));
        return out;
      endmethod
    endinterface);

  interface Put put;
    method Action put(Flit#(fw) f) if (allTxNotFull());
      Bool placed = False;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (f.vc == fromInteger(v)) begin
          txQ[v].enq(f);
          placed = True;
        end
      if (!placed) txQ[0].enq(f);
    endmethod
  endinterface

  interface Get get;
    method ActionValue#(Flit#(fw)) get() if (isValid(pickAnyVc()));
      UInt#(vcw) win = fromMaybe(0, pickAnyVc());
      Flit#(fw) out = unpack(0);
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (win == fromInteger(v)) begin
          out = rxQ[v].first;
          rxQ[v].deq;
          deqRxW[v] <= True;
        end
      if (out.kind == FlitHead)
        rxAnyLock <= tagged Valid win;
      else if (out.kind == FlitTail)
        rxAnyLock <= tagged Invalid;
      if (valueOf(nVc) > 1 && out.kind != FlitHead && out.kind != FlitBody)
        rxTurn <= wrapMod(zeroExtend(win) + 1, valueOf(nVc));
      return out;
    endmethod
  endinterface

  interface putVc = vcPuts;
  interface getVc = vcGets;
  interface getVnet = vnetGets;

  interface FlitTx nocTx;
    method Bool      valid = txValidR;
    method Flit#(fw) flit  = txFlitR;
    method Action credit(Bool v, UInt#(4) vc);
      credInW <= v;
      credVcW <= vc;
    endmethod
  endinterface

  interface FlitRx nocRx;
    method Action send(Bool v, Flit#(fw) f);
      rxValidW <= v;
      rxFlitW  <= f;
    endmethod
    method Bool     creditValid = rxCredVR;
    method UInt#(4) creditVc    = rxCredVcR;
  endinterface
endmodule

// Concentrated Mesh (CMesh) local concentrator multiplexing c endpoints onto 1 router local port.
interface Concentrator#(numeric type c, numeric type nVc, numeric type fw);
  interface Vector#(c, FlitRx#(fw)) epIn;
  interface Vector#(c, FlitTx#(fw)) epOut;
  interface FlitTx#(fw)             netTx;
  interface FlitRx#(fw)             netRx;
endinterface

module mkConcentrator#(UInt#(8) baseEp, ArbPolicy arb, Integer bufDepth)(Concentrator#(c, nVc, fw))
    provisos (
      Add#(1, _a, c),
      Add#(1, _b, nVc),
      Add#(32, _c, fw),
      Log#(c, cw),
      Add#(cw, 1, cw1),
      Add#(_cPad, cw, 8),
      Log#(nVc, vcw),
      Add#(vcw, 1, vcw1),
      Add#(_vcPad, vcw, 4),
      Bits#(Flit#(fw), _flitSz)
    );
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;

  // Upstream path: c endpoints -> 1 router inject port (wormhole-safe per-VC locking).
  Vector#(c, Vector#(nVc, FIFOF#(Flit#(fw)))) upQ <- replicateM(replicateM(mkUGSizedFIFOF(depth)));
  Vector#(nVc, Reg#(UInt#(8))) netCredits <- replicateM(mkReg(fromInteger(depth)));
  Vector#(nVc, Reg#(Maybe#(UInt#(cw)))) upOwner <- replicateM(mkReg(tagged Invalid));
  Vector#(c, Reg#(UInt#(vcw))) upInTurn <- replicateM(mkReg(0));
  Reg#(UInt#(cw)) upEpTurn <- mkReg(0);
  Reg#(Vector#(c, Bit#(c))) upMat <- mkReg(initMatrix);
  Reg#(Bool) netTxValidR <- mkReg(False);
  Reg#(Flit#(fw)) netTxFlitR <- mkReg(unpack(0));
  Vector#(c, Reg#(Bool)) epCredVR <- replicateM(mkReg(False));
  Vector#(c, Reg#(UInt#(4))) epCredVcR <- replicateM(mkReg(0));

  Vector#(c, Wire#(Bool)) epInVW <- replicateM(mkDWire(False));
  Vector#(c, Wire#(Flit#(fw))) epInFW <- replicateM(mkDWire(unpack(0)));
  Wire#(Bool) netCredW <- mkDWire(False);
  Wire#(UInt#(4)) netCredVcW <- mkDWire(0);

  // Downstream path: 1 router deliver port -> c endpoints (demuxed by FlitHdr.dest - baseEp).
  Vector#(nVc, FIFOF#(Flit#(fw))) dnQ <- replicateM(mkUGSizedFIFOF(depth));
  Vector#(c, Vector#(nVc, Reg#(UInt#(8)))) epCredits <- replicateM(replicateM(mkReg(fromInteger(depth))));
  Vector#(nVc, Reg#(Maybe#(UInt#(cw)))) dnVcEp <- replicateM(mkReg(tagged Invalid));
  Vector#(c, Reg#(UInt#(vcw))) dnOutTurn <- replicateM(mkReg(0));
  Vector#(c, Reg#(Bool)) epOutValidR <- replicateM(mkReg(False));
  Vector#(c, Reg#(Flit#(fw))) epOutFlitR <- replicateM(mkReg(unpack(0)));
  Reg#(Bool) netCredOutVR <- mkReg(False);
  Reg#(UInt#(4)) netCredOutVcR <- mkReg(0);

  Wire#(Bool) netRxVW <- mkDWire(False);
  Wire#(Flit#(fw)) netRxFW <- mkDWire(unpack(0));
  Vector#(c, Wire#(Bool)) epCredInW <- replicateM(mkDWire(False));
  Vector#(c, Wire#(UInt#(4))) epCredInVcW <- replicateM(mkDWire(0));

  for (Integer k = 0; k < valueOf(c); k = k + 1)
    for (Integer v = 0; v < valueOf(nVc); v = v + 1)
      rule up_enq (epInVW[k] && epInFW[k].vc == fromInteger(v) && upQ[k][v].notFull);
        upQ[k][v].enq(epInFW[k]);
      endrule

  for (Integer v = 0; v < valueOf(nVc); v = v + 1)
    rule dn_enq (netRxVW && netRxFW.vc == fromInteger(v) && dnQ[v].notFull);
      dnQ[v].enq(netRxFW);
    endrule

  rule step_up;
    Vector#(c, Bool) epHas = replicate(False);
    Vector#(c, UInt#(vcw)) epSelV = replicate(0);
    Vector#(c, UInt#(4)) epSelV4 = replicate(0);
    Vector#(c, UInt#(2)) epSelQos = replicate(0);
    Vector#(c, Flit#(fw)) epSelF = replicate(unpack(0));

    for (Integer k = 0; k < valueOf(c); k = k + 1) begin
      Vector#(nVc, Bool) reqV = newVector;
      Vector#(nVc, UInt#(2)) qosV = newVector;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
        Bool has = upQ[k][v].notEmpty;
        Flit#(fw) f = upQ[k][v].first;
        Bool lockOk = False;
        case (upOwner[v]) matches
          tagged Invalid: lockOk = isHeadFlit(f);
          tagged Valid .ow: lockOk = !isHeadFlit(f) && (ow == fromInteger(k));
        endcase
        reqV[v] = has && (netCredits[v] > 0) && lockOk;
        qosV[v] = f.qos;
      end
      Maybe#(UInt#(vcw)) pv = tagged Invalid;
      if (valueOf(nVc) == 1) begin
        if (reqV[0]) pv = tagged Valid 0;
      end else begin
        pv = (arb == ArbQos) ? qosPick(reqV, qosV, upInTurn[k]) : rrPick(reqV, upInTurn[k]);
      end
      if (pv matches tagged Valid .sv) begin
        epHas[k] = True;
        epSelV[k] = sv;
        epSelV4[k] = zeroExtend(sv);
        for (Integer v = 0; v < valueOf(nVc); v = v + 1)
          if (sv == fromInteger(v)) begin
            epSelF[k] = upQ[k][v].first;
            epSelQos[k] = upQ[k][v].first.qos;
          end
      end
    end

    Maybe#(UInt#(cw)) pickK = tagged Invalid;
    if (valueOf(c) == 1) begin
      if (epHas[0]) pickK = tagged Valid 0;
    end else if (arb == ArbMatrix) begin
      pickK = matrixPick(epHas, upMat);
    end else if (arb == ArbQos) begin
      pickK = qosPick(epHas, epSelQos, upEpTurn);
    end else begin
      pickK = rrPick(epHas, upEpTurn);
    end

    if (pickK matches tagged Valid .wk) begin
      Flit#(fw) wf = unpack(0);
      UInt#(4) wv4 = 0;
      UInt#(vcw) wv = 0;
      for (Integer k = 0; k < valueOf(c); k = k + 1)
        if (wk == fromInteger(k)) begin
          wf = epSelF[k];
          wv4 = epSelV4[k];
          wv = epSelV[k];
          epCredVR[k] <= True;
          epCredVcR[k] <= wv4;
          if (valueOf(nVc) > 1) upInTurn[k] <= wrapMod(zeroExtend(wv) + 1, valueOf(nVc));
          for (Integer v = 0; v < valueOf(nVc); v = v + 1)
            if (wv4 == fromInteger(v)) upQ[k][v].deq;
        end else begin
          epCredVR[k] <= False;
        end
      netTxValidR <= True;
      netTxFlitR  <= wf;
      if (valueOf(c) > 1) begin
        if (arb == ArbMatrix) upMat <= matrixUpdate(upMat, wk);
        else upEpTurn <= wrapMod(zeroExtend(wk) + 1, valueOf(c));
      end
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (wv4 == fromInteger(v)) begin
          if (wf.kind == FlitHead) upOwner[v] <= tagged Valid wk;
          else if (wf.kind == FlitTail) upOwner[v] <= tagged Invalid;
        end
      for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
        Bool dec = (wv4 == fromInteger(v));
        Bool inc = netCredW && (netCredVcW == fromInteger(v));
        if (dec && !inc) netCredits[v] <= netCredits[v] - 1;
        else if (!dec && inc) netCredits[v] <= netCredits[v] + 1;
      end
    end else begin
      netTxValidR <= False;
      for (Integer k = 0; k < valueOf(c); k = k + 1) epCredVR[k] <= False;
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (netCredW && (netCredVcW == fromInteger(v)))
          netCredits[v] <= netCredits[v] + 1;
    end
  endrule

  rule step_dn;
    // Allow at most 1 VC dequeue from dnQ per cycle so netCredOutVR returns exact 1 credit.
    Vector#(c, Vector#(nVc, Bool)) cand = replicate(replicate(False));
    Vector#(c, Bool) epActive = replicate(False);
    for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
      if (dnQ[v].notEmpty) begin
        Flit#(fw) f = dnQ[v].first;
        UInt#(cw) dstEp = 0;
        Bool routeOk = False;
        if (isHeadFlit(f)) begin
          FlitHdr hdr = unpackHdr(truncate(f.payload));
          UInt#(8) rel = hdr.dest - baseEp;
          dstEp = (rel < fromInteger(valueOf(c))) ? truncate(rel) : 0;
          routeOk = True;
        end else if (dnVcEp[v] matches tagged Valid .savedEp) begin
          dstEp = savedEp;
          routeOk = True;
        end
        if (routeOk) begin
          for (Integer k = 0; k < valueOf(c); k = k + 1)
            if (dstEp == fromInteger(k) && epCredits[k][v] > 0) begin
              cand[k][v] = True;
              epActive[k] = True;
            end
        end
      end
    end

    // Pick at most 1 (v) globally across all downstream endpoints to honor single-channel credit return.
    Maybe#(Tuple2#(UInt#(cw), UInt#(vcw))) gWin = tagged Invalid;
    for (Integer k = 0; k < valueOf(c); k = k + 1) begin
      if (!isValid(gWin) && epActive[k]) begin
        Maybe#(UInt#(vcw)) pv = (valueOf(nVc) == 1)
          ? (cand[k][0] ? tagged Valid 0 : tagged Invalid)
          : rrPick(cand[k], dnOutTurn[k]);
        if (pv matches tagged Valid .sv)
          gWin = tagged Valid tuple2(fromInteger(k), sv);
      end
    end

    UInt#(4) winV4 = 0;
    UInt#(cw) winK = 0;
    Bool anyDn = False;
    if (gWin matches tagged Valid .pair) begin
      anyDn = True;
      winK  = tpl_1(pair);
      winV4 = zeroExtend(tpl_2(pair));
      Flit#(fw) wf = unpack(0);
      for (Integer v = 0; v < valueOf(nVc); v = v + 1)
        if (winV4 == fromInteger(v)) begin
          wf = dnQ[v].first;
          dnQ[v].deq;
          if (wf.kind == FlitHead) dnVcEp[v] <= tagged Valid winK;
          else if (wf.kind == FlitTail) dnVcEp[v] <= tagged Invalid;
        end
      netCredOutVR  <= True;
      netCredOutVcR <= winV4;
      for (Integer k = 0; k < valueOf(c); k = k + 1) begin
        if (winK == fromInteger(k)) begin
          epOutValidR[k] <= True;
          epOutFlitR[k]  <= wf;
          if (valueOf(nVc) > 1) dnOutTurn[k] <= wrapMod(zeroExtend(tpl_2(pair)) + 1, valueOf(nVc));
        end else begin
          epOutValidR[k] <= False;
        end
      end
    end else begin
      netCredOutVR <= False;
      for (Integer k = 0; k < valueOf(c); k = k + 1) epOutValidR[k] <= False;
    end

    for (Integer k = 0; k < valueOf(c); k = k + 1)
      for (Integer v = 0; v < valueOf(nVc); v = v + 1) begin
        Bool dec = anyDn && (winK == fromInteger(k)) && (winV4 == fromInteger(v));
        Bool inc = epCredInW[k] && (epCredInVcW[k] == fromInteger(v));
        if (dec && !inc) epCredits[k][v] <= epCredits[k][v] - 1;
        else if (!dec && inc) epCredits[k][v] <= epCredits[k][v] + 1;
      end
  endrule

  Vector#(c, FlitRx#(fw)) epInVec = newVector;
  Vector#(c, FlitTx#(fw)) epOutVec = newVector;
  for (Integer k = 0; k < valueOf(c); k = k + 1) begin
    epInVec[k] = (interface FlitRx;
      method Action send(Bool v, Flit#(fw) f);
        epInVW[k] <= v;
        epInFW[k] <= f;
      endmethod
      method Bool     creditValid = epCredVR[k];
      method UInt#(4) creditVc    = epCredVcR[k];
    endinterface);
    epOutVec[k] = (interface FlitTx;
      method Bool      valid = epOutValidR[k];
      method Flit#(fw) flit  = epOutFlitR[k];
      method Action credit(Bool v, UInt#(4) vc);
        epCredInW[k]   <= v;
        epCredInVcW[k] <= vc;
      endmethod
    endinterface);
  end

  interface epIn  = epInVec;
  interface epOut = epOutVec;
  interface FlitTx netTx;
    method Bool      valid = netTxValidR;
    method Flit#(fw) flit  = netTxFlitR;
    method Action credit(Bool v, UInt#(4) vc);
      netCredW   <= v;
      netCredVcW <= vc;
    endmethod
  endinterface
  interface FlitRx netRx;
    method Action send(Bool v, Flit#(fw) f);
      netRxVW <= v;
      netRxFW <= f;
    endmethod
    method Bool     creditValid = netCredOutVR;
    method UInt#(4) creditVc    = netCredOutVcR;
  endinterface
endmodule

module mkTieOffFlitTx#(FlitTx#(fw) tx)(Empty);
  rule tie;
    tx.credit(False, 0);
  endrule
endmodule

module mkTieOffFlitRx#(FlitRx#(fw) rx)(Empty)
    provisos (Bits#(Flit#(fw), _flitSz));
  rule tie;
    rx.send(False, unpack(0));
  endrule
endmodule

module mkTieOffFlitPort#(FlitRx#(fw) rx, FlitTx#(fw) tx)(Empty)
    provisos (Bits#(Flit#(fw), _flitSz));
  mkTieOffFlitRx(rx);
  mkTieOffFlitTx(tx);
endmodule

endpackage
