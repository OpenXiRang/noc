package NocNi;

import Vector::*;
import FIFOF::*;
import DReg::*;
import GetPut::*;
import Connectable::*;
import RegIf::*;
import MemIf::*;
import Noc::*;
import NocTypes::*;
import NocRouter::*;

// Protocol-agnostic Network Interface for RegTarget / RegManager (VNet 0 = Req, VNet 1 = Rsp).
interface NocRegInitiator#(numeric type aw, numeric type dw);
  interface RegTarget#(aw, dw) tgt;
  interface FlitTx#(64)        nocTx;
  interface FlitRx#(64)        nocRx;
endinterface

typedef enum {
  RI_IDLE,
  RI_TX_HEAD,
  RI_TX_TAIL,
  RI_WAIT_RSP,
  RI_RSP_HOLD,
  RI_ERR_HOLD
} RegInitState deriving (Bits, Eq);

module mkNocRegInitiator#(
    UInt#(8) myId,
    Integer reqVc,
    Integer rspVc,
    Vector#(k, AddrRule#(32)) sam,
    Integer bufDepth
  )(NocRegInitiator#(32, 32))
    provisos (Add#(1, _k, k));
  if (reqVc < 0 || reqVc >= 8 || rspVc < 0 || rspVc >= 8)
    error("NocRegInitiator: VC index out of range 0..7");
  FlitEp#(8, 64) ep <- mkFlitEndpoint(bufDepth);

  Reg#(RegInitState)   st       <- mkReg(RI_IDLE);
  Reg#(RegReq#(32, 32)) heldReq <- mkReg(unpack(0));
  Reg#(UInt#(8))       heldDest <- mkReg(0);
  Reg#(RegRsp#(32))    rspR     <- mkReg(unpack(0));
  Reg#(Bit#(6))        txnR     <- mkReg(0);

  Wire#(Bool)          inVW     <- mkDWire(False);
  Wire#(RegReq#(32, 32)) inRW   <- mkDWire(unpack(0));

  rule accept (st == RI_IDLE && inVW);
    case (matchAddrRule(sam, inRW.addr)) matches
      tagged Valid .dst: begin
        heldReq  <= inRW;
        heldDest <= dst;
        st       <= RI_TX_HEAD;
      end
      tagged Invalid: begin
        rspR <= regErr;
        st   <= RI_ERR_HOLD;
      end
    endcase
  endrule

  rule tx_head (st == RI_TX_HEAD);
    FlitHdr hdr = FlitHdr {
      dest:   heldDest,
      src:    myId,
      vnet:   vnetToUInt(VnReq),
      qos:    qosToUInt(QosNorm),
      txnId:  txnR,
      opcode: {3'b000, pack(heldReq.write)},
      rsvd:   2'b00
    };
    ep.putVc[reqVc].put(Flit {
      kind:    FlitHead,
      vc:      fromInteger(reqVc),
      vnet:    vnetToUInt(VnReq),
      qos:     qosToUInt(QosNorm),
      payload: {heldReq.addr, packHdr(hdr)}
    });
    st <= RI_TX_TAIL;
  endrule

  rule tx_tail (st == RI_TX_TAIL);
    Bit#(64) pay = {27'd0, pack(heldReq.write), heldReq.wstrb, heldReq.wdata};
    ep.putVc[reqVc].put(Flit {
      kind:    FlitTail,
      vc:      fromInteger(reqVc),
      vnet:    vnetToUInt(VnReq),
      qos:     qosToUInt(QosNorm),
      payload: pay
    });
    st <= RI_WAIT_RSP;
  endrule

  rule rx_rsp (st == RI_WAIT_RSP);
    let f <- ep.getVnet[1].get;
    FlitHdr hdr = unpackHdr(truncate(f.payload));
    rspR <= RegRsp {
      rdata: f.payload[63:32],
      err:   hdr.opcode[0] == 1'b1
    };
    txnR <= txnR + 1;
    st   <= RI_RSP_HOLD;
  endrule

  rule clr_rsp (st == RI_RSP_HOLD || st == RI_ERR_HOLD);
    st <= RI_IDLE;
  endrule

  interface RegTarget tgt;
    method Action req(Bool valid, RegReq#(32, 32) r);
      inVW <= valid;
      inRW <= r;
    endmethod
    method Bool        ready    = (st == RI_IDLE);
    method Bool        rspValid = (st == RI_RSP_HOLD || st == RI_ERR_HOLD);
    method RegRsp#(32) rsp      = rspR;
  endinterface

  interface nocTx = ep.nocTx;
  interface nocRx = ep.nocRx;
endmodule

interface NocRegResponder#(numeric type aw, numeric type dw);
  interface RegManager#(aw, dw) mgr;
  interface FlitTx#(64)         nocTx;
  interface FlitRx#(64)         nocRx;
endinterface

typedef enum {
  RR_RX_HEAD,
  RR_RX_TAIL,
  RR_BUS,
  RR_TX_RSP
} RegRespState deriving (Bits, Eq);

module mkNocRegResponder#(
    UInt#(8) myId,
    Integer rspVc,
    Integer bufDepth
  )(NocRegResponder#(32, 32));
  if (rspVc < 0 || rspVc >= 8)
    error("NocRegResponder: rspVc out of range 0..7");
  FlitEp#(8, 64) ep <- mkFlitEndpoint(bufDepth);

  Reg#(RegRespState)    st      <- mkReg(RR_RX_HEAD);
  Reg#(FlitHdr)         reqHdr  <- mkReg(unpack(0));
  Reg#(RegReq#(32, 32)) busReq  <- mkReg(unpack(0));
  Reg#(RegRsp#(32))     busRsp  <- mkReg(unpack(0));

  Wire#(Bool)       dnRdyW  <- mkDWire(False);
  Wire#(Bool)       dnRspVW <- mkDWire(False);
  Wire#(RegRsp#(32)) dnRspW <- mkDWire(unpack(0));

  rule rx_head (st == RR_RX_HEAD);
    let f <- ep.getVnet[0].get;
    FlitHdr hdr = unpackHdr(truncate(f.payload));
    reqHdr <= hdr;
    busReq <= RegReq {
      addr:  f.payload[63:32],
      write: hdr.opcode[0] == 1'b1,
      wdata: 0,
      wstrb: 0
    };
    if (f.kind == FlitSingle)
      st <= RR_BUS;
    else
      st <= RR_RX_TAIL;
  endrule

  rule rx_tail (st == RR_RX_TAIL);
    let f <- ep.getVnet[0].get;
    let r = busReq;
    r.wdata = f.payload[31:0];
    r.wstrb = f.payload[35:32];
    r.write = (f.payload[36] == 1'b1);
    busReq <= r;
    st <= RR_BUS;
  endrule

  rule wait_bus (st == RR_BUS && dnRspVW);
    busRsp <= dnRspW;
    st <= RR_TX_RSP;
  endrule

  rule tx_rsp (st == RR_TX_RSP);
    FlitHdr rhdr = FlitHdr {
      dest:   reqHdr.src,
      src:    myId,
      vnet:   vnetToUInt(VnRsp),
      qos:    reqHdr.qos,
      txnId:  reqHdr.txnId,
      opcode: {3'b000, pack(busRsp.err)},
      rsvd:   2'b00
    };
    ep.putVc[rspVc].put(Flit {
      kind:    FlitSingle,
      vc:      fromInteger(rspVc),
      vnet:    vnetToUInt(VnRsp),
      qos:     reqHdr.qos,
      payload: {busRsp.rdata, packHdr(rhdr)}
    });
    st <= RR_RX_HEAD;
  endrule

  interface RegManager mgr;
    method Bool           valid = (st == RR_BUS);
    method RegReq#(32, 32) req  = busReq;
    method Action ready(Bool r);
      dnRdyW <= r;
    endmethod
    method Action resp(Bool v, RegRsp#(32) x);
      dnRspVW <= v;
      dnRspW  <= x;
    endmethod
  endinterface

  interface nocTx = ep.nocTx;
  interface nocRx = ep.nocRx;
endmodule

// FlooNoC-inspired Dual-Channel Wide (128b data) / Narrow (64b control) Memory NI.
interface NocMemWideNarrowInitiator#(numeric type aw, numeric type dw, numeric type iw);
  interface MemTarget#(aw, dw, iw) tgt;
  interface FlitTx#(64)            narrowTx;
  interface FlitRx#(64)            narrowRx;
  interface FlitTx#(128)           wideTx;
  interface FlitRx#(128)           wideRx;
endinterface

typedef enum {
  MI_IDLE,
  MI_SEND_NHEAD,
  MI_SEND_NTAIL,
  MI_SEND_WBEAT0,
  MI_STREAM_WDATA,
  MI_WAIT_NACK,
  MI_WAIT_RRSP,
  MI_ERR_DRAIN,
  MI_ERR_HOLD
} MemInitState deriving (Bits, Eq);

module mkNocMemWideNarrowInitiator#(
    UInt#(8) myId,
    Integer reqVc,
    Integer wideVc,
    Vector#(k, AddrRule#(32)) sam,
    Integer bufDepth
  )(NocMemWideNarrowInitiator#(32, 64, 4))
    provisos (Add#(1, _k, k));
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;
  if (reqVc < 0 || reqVc >= 8 || wideVc < 0 || wideVc >= 8)
    error("NocMemWideNarrowInitiator: VC index out of range 0..7");

  FlitEp#(8, 64)  narrowEp <- mkFlitEndpoint(depth);
  FlitEp#(8, 128) wideEp   <- mkFlitEndpoint(depth);
  FIFOF#(MemReq#(32, 64, 4)) wStgQ <- mkUGSizedFIFOF(depth);

  Reg#(MemInitState)      st        <- mkReg(MI_IDLE);
  Reg#(MemReq#(32, 64, 4)) heldReq  <- mkReg(unpack(0));
  Reg#(UInt#(8))          heldDest  <- mkReg(0);
  Reg#(Bool)              wLastSeen <- mkReg(False);
  Reg#(Bool)              rspHoldV  <- mkDReg(False);
  Reg#(MemRsp#(64, 4))    rspHoldX  <- mkReg(unpack(0));
  Reg#(Bool)              rStarted  <- mkReg(False);

  Wire#(Bool)               inVW    <- mkDWire(False);
  Wire#(MemReq#(32, 64, 4)) inRW    <- mkDWire(unpack(0));
  Wire#(Bool)               streamDone <- mkDWire(False);

  rule accept (st == MI_IDLE && inVW && !rspHoldV);
    case (matchAddrRule(sam, inRW.addr)) matches
      tagged Valid .dst: begin
        heldReq   <= inRW;
        heldDest  <= dst;
        wLastSeen <= inRW.last;
        st        <= MI_SEND_NHEAD;
      end
      tagged Invalid: begin
        heldReq <= inRW;
        if (inRW.write && !inRW.last)
          st <= MI_ERR_DRAIN;
        else
          st <= MI_ERR_HOLD;
      end
    endcase
  endrule

  rule err_drain (st == MI_ERR_DRAIN && inVW && inRW.last);
    st <= MI_ERR_HOLD;
  endrule

  rule err_emit (st == MI_ERR_HOLD);
    rspHoldV <= True;
    rspHoldX <= MemRsp { rdata: 0, err: True, last: True, id: heldReq.id, excl: False };
    st       <= MI_IDLE;
  endrule

  rule send_nhead (st == MI_SEND_NHEAD);
    FlitHdr hdr = FlitHdr {
      dest:   heldDest,
      src:    myId,
      vnet:   vnetToUInt(VnReq),
      qos:    qosToUInt(QosNorm),
      txnId:  zeroExtend(heldReq.id),
      opcode: heldReq.amo[3:0],
      rsvd:   {pack(heldReq.lock), pack(heldReq.write)}
    };
    narrowEp.putVc[reqVc].put(Flit {
      kind:    FlitHead,
      vc:      fromInteger(reqVc),
      vnet:    vnetToUInt(VnReq),
      qos:     qosToUInt(QosNorm),
      payload: {heldReq.addr, packHdr(hdr)}
    });
    st <= MI_SEND_NTAIL;
  endrule

  rule send_ntail (st == MI_SEND_NTAIL);
    Bit#(64) pay = {39'd0, heldReq.id, heldReq.amo[4], heldReq.cache,
                    heldReq.prot, heldReq.burst, heldReq.size, heldReq.len};
    narrowEp.putVc[reqVc].put(Flit {
      kind:    FlitTail,
      vc:      fromInteger(reqVc),
      vnet:    vnetToUInt(VnReq),
      qos:     qosToUInt(QosNorm),
      payload: pay
    });
    if (heldReq.write)
      st <= MI_SEND_WBEAT0;
    else begin
      rStarted <= False;
      st <= MI_WAIT_RRSP;
    end
  endrule

  rule send_wbeat0 (st == MI_SEND_WBEAT0);
    FlitHdr whdr = FlitHdr {
      dest:   heldDest,
      src:    myId,
      vnet:   vnetToUInt(VnWide),
      qos:    qosToUInt(QosNorm),
      txnId:  zeroExtend(heldReq.id),
      opcode: 4'd1,
      rsvd:   2'b00
    };
    Bit#(128) pay = {24'd0, heldReq.wstrb, heldReq.wdata, packHdr(whdr)};
    wideEp.putVc[wideVc].put(Flit {
      kind:    heldReq.last ? FlitSingle : FlitHead,
      vc:      fromInteger(wideVc),
      vnet:    vnetToUInt(VnWide),
      qos:     qosToUInt(QosNorm),
      payload: pay
    });
    if (heldReq.last)
      st <= MI_WAIT_NACK;
    else
      st <= MI_STREAM_WDATA;
  endrule

  rule cap_wbeat (st == MI_STREAM_WDATA && !wLastSeen && inVW && wStgQ.notFull);
    wStgQ.enq(inRW);
    if (inRW.last) wLastSeen <= True;
  endrule

  rule drain_wbeat (st == MI_STREAM_WDATA && wStgQ.notEmpty);
    let r = wStgQ.first;
    wStgQ.deq;
    Bit#(128) pay = {24'd0, r.wstrb, r.wdata, 32'd0};
    wideEp.putVc[wideVc].put(Flit {
      kind:    r.last ? FlitTail : FlitBody,
      vc:      fromInteger(wideVc),
      vnet:    vnetToUInt(VnWide),
      qos:     qosToUInt(QosNorm),
      payload: pay
    });
    if (r.last) streamDone <= True;
  endrule

  rule fin_wstream (st == MI_STREAM_WDATA && streamDone);
    st <= MI_WAIT_NACK;
  endrule

  rule rx_nack (st == MI_WAIT_NACK);
    let f <- narrowEp.getVnet[1].get;
    FlitHdr hdr = unpackHdr(truncate(f.payload));
    rspHoldV <= True;
    rspHoldX <= MemRsp {
      rdata: 0,
      err:   hdr.opcode[0] == 1'b1,
      last:  True,
      id:    truncate(hdr.txnId),
      excl:  hdr.opcode[1] == 1'b1
    };
    st <= MI_IDLE;
  endrule

  rule rx_rrsp (st == MI_WAIT_RRSP);
    let f <- wideEp.getVnet[1].get;
    Bool isLast = isTailFlit(f);
    rspHoldV <= True;
    rspHoldX <= MemRsp {
      rdata: f.payload[95:32],
      err:   f.payload[96] == 1'b1,
      last:  isLast,
      id:    f.payload[101:98],
      excl:  f.payload[97] == 1'b1
    };
    rStarted <= !isLast;
    if (isLast) st <= MI_IDLE;
  endrule

  interface MemTarget tgt;
    method Action req(Bool valid, MemReq#(32, 64, 4) r);
      inVW <= valid;
      inRW <= r;
    endmethod
    method Bool ready =
      ((st == MI_IDLE) && !rspHoldV)
      || (st == MI_ERR_DRAIN)
      || ((st == MI_STREAM_WDATA) && !wLastSeen && wStgQ.notFull);
    method Bool            rspValid = rspHoldV;
    method MemRsp#(64, 4)  rsp      = rspHoldX;
  endinterface

  interface narrowTx = narrowEp.nocTx;
  interface narrowRx = narrowEp.nocRx;
  interface wideTx   = wideEp.nocTx;
  interface wideRx   = wideEp.nocRx;
endmodule

interface NocMemWideNarrowResponder#(numeric type aw, numeric type dw, numeric type iw);
  interface MemManager#(aw, dw, iw) mgr;
  interface FlitTx#(64)             narrowTx;
  interface FlitRx#(64)             narrowRx;
  interface FlitTx#(128)            wideTx;
  interface FlitRx#(128)            wideRx;
endinterface

typedef enum {
  MR_RX_NHEAD,
  MR_RX_NTAIL,
  MR_READ_ISSUE,
  MR_READ_WAIT,
  MR_READ_TX,
  MR_WRITE_RX,
  MR_WRITE_BEAT,
  MR_WRITE_ACK,
  MR_WRITE_NACK
} MemRespState deriving (Bits, Eq);

module mkNocMemWideNarrowResponder#(
    UInt#(8) myId,
    Integer rspVc,
    Integer wideRspVc,
    Integer bufDepth
  )(NocMemWideNarrowResponder#(32, 64, 4));
  Integer depth = (bufDepth < 2) ? 2 : bufDepth;
  if (rspVc < 0 || rspVc >= 8 || wideRspVc < 0 || wideRspVc >= 8)
    error("NocMemWideNarrowResponder: VC index out of range 0..7");

  FlitEp#(8, 64)  narrowEp <- mkFlitEndpoint(depth);
  FlitEp#(8, 128) wideEp   <- mkFlitEndpoint(depth);
  FIFOF#(MemRsp#(64, 4)) rdRspQ <- mkUGSizedFIFOF(depth);

  Reg#(MemRespState)       st      <- mkReg(MR_RX_NHEAD);
  Reg#(FlitHdr)            reqHdr  <- mkReg(unpack(0));
  Reg#(MemReq#(32, 64, 4)) curReq  <- mkReg(unpack(0));
  Reg#(MemRsp#(64, 4))     ackRsp  <- mkReg(unpack(0));
  Reg#(Bool)               rdFirst <- mkReg(True);

  Wire#(Bool)            dnRdyW  <- mkDWire(False);
  Wire#(Bool)            dnRspVW <- mkDWire(False);
  Wire#(MemRsp#(64, 4))  dnRspW  <- mkDWire(unpack(0));

  rule rx_nhead (st == MR_RX_NHEAD);
    let f <- narrowEp.getVnet[0].get;
    FlitHdr hdr = unpackHdr(truncate(f.payload));
    reqHdr <= hdr;
    curReq <= MemReq {
      addr:  f.payload[63:32],
      write: hdr.rsvd[0] == 1'b1,
      wdata: 0,
      wstrb: 0,
      len:   0,
      size:  2,
      burst: 1,
      id:    truncate(hdr.txnId),
      last:  True,
      lock:  hdr.rsvd[1] == 1'b1,
      amo:   {1'b0, hdr.opcode},
      prot:  0,
      cache: 0
    };
    st <= MR_RX_NTAIL;
  endrule

  rule rx_ntail (st == MR_RX_NTAIL);
    let f <- narrowEp.getVnet[0].get;
    let r = curReq;
    r.len   = f.payload[7:0];
    r.size  = f.payload[10:8];
    r.burst = f.payload[12:11];
    r.prot  = f.payload[15:13];
    r.cache = f.payload[19:16];
    r.amo   = {f.payload[20], r.amo[3:0]};
    r.id    = f.payload[24:21];
    curReq <= r;
    if (r.write)
      st <= MR_WRITE_RX;
    else begin
      rdFirst <= True;
      st <= MR_READ_ISSUE;
    end
  endrule

  rule issue_read (st == MR_READ_ISSUE && dnRdyW);
    if (dnRspVW && rdRspQ.notFull) begin
      rdRspQ.enq(dnRspW);
      if (dnRspW.last) st <= MR_READ_TX;
      else st <= MR_READ_WAIT;
    end else begin
      st <= MR_READ_WAIT;
    end
  endrule

  rule cap_read (st == MR_READ_WAIT && dnRspVW && rdRspQ.notFull);
    rdRspQ.enq(dnRspW);
    if (dnRspW.last) st <= MR_READ_TX;
  endrule

  rule send_read_tx (st == MR_READ_TX && rdRspQ.notEmpty);
    let rsp = rdRspQ.first;
    rdRspQ.deq;
    FlitKind k = (rdFirst && rsp.last) ? FlitSingle : (rdFirst ? FlitHead : (rsp.last ? FlitTail : FlitBody));
    FlitHdr rhdr = FlitHdr {
      dest:   reqHdr.src,
      src:    myId,
      vnet:   vnetToUInt(VnRsp),
      qos:    reqHdr.qos,
      txnId:  reqHdr.txnId,
      opcode: 4'd0,
      rsvd:   2'b00
    };
    Bit#(128) pay = {26'd0, rsp.id, pack(rsp.excl), pack(rsp.err), rsp.rdata, packHdr(rhdr)};
    wideEp.putVc[wideRspVc].put(Flit {
      kind:    k,
      vc:      fromInteger(wideRspVc),
      vnet:    vnetToUInt(VnRsp),
      qos:     reqHdr.qos,
      payload: pay
    });
    rdFirst <= False;
    if (rsp.last) st <= MR_RX_NHEAD;
  endrule

  rule rx_wbeat (st == MR_WRITE_RX);
    let f <- wideEp.getVnet[3].get;
    let r = curReq;
    r.wdata = f.payload[95:32];
    r.wstrb = f.payload[103:96];
    r.last  = isTailFlit(f);
    curReq <= r;
    st <= MR_WRITE_BEAT;
  endrule

  rule drive_wbeat (st == MR_WRITE_BEAT && dnRdyW);
    if (!curReq.last) begin
      let r = curReq;
      Bit#(32) stepBytes = 32'd1 << curReq.size;
      if (curReq.burst == 2'd1) r.addr = curReq.addr + stepBytes;
      curReq <= r;
      st <= MR_WRITE_RX;
    end else if (dnRspVW) begin
      ackRsp <= dnRspW;
      st <= MR_WRITE_NACK;
    end else begin
      st <= MR_WRITE_ACK;
    end
  endrule

  rule wait_wack (st == MR_WRITE_ACK && dnRspVW);
    ackRsp <= dnRspW;
    st <= MR_WRITE_NACK;
  endrule

  rule send_nack (st == MR_WRITE_NACK);
    FlitHdr rhdr = FlitHdr {
      dest:   reqHdr.src,
      src:    myId,
      vnet:   vnetToUInt(VnRsp),
      qos:    reqHdr.qos,
      txnId:  reqHdr.txnId,
      opcode: {2'b00, pack(ackRsp.excl), pack(ackRsp.err)},
      rsvd:   2'b00
    };
    narrowEp.putVc[rspVc].put(Flit {
      kind:    FlitSingle,
      vc:      fromInteger(rspVc),
      vnet:    vnetToUInt(VnRsp),
      qos:     reqHdr.qos,
      payload: {32'd0, packHdr(rhdr)}
    });
    st <= MR_RX_NHEAD;
  endrule

  interface MemManager mgr;
    method Bool              valid = (st == MR_READ_ISSUE) || (st == MR_WRITE_BEAT);
    method MemReq#(32, 64, 4) req  = curReq;
    method Action ready(Bool r);
      dnRdyW <= r;
    endmethod
    method Action resp(Bool v, MemRsp#(64, 4) x);
      dnRspVW <= v;
      dnRspW  <= x;
    endmethod
  endinterface

  interface narrowTx = narrowEp.nocTx;
  interface narrowRx = narrowEp.nocRx;
  interface wideTx   = wideEp.nocTx;
  interface wideRx   = wideEp.nocRx;
endmodule

endpackage
