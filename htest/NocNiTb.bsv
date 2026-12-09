package NocNiTb;

import Vector::*;
import RegIf::*;
import Waist::*;
import MemIf::*;
import Stream::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocTopo::*;
import NocRouter::*;
import NocNi::*;
import NocStream::*;

(* synthesize *)
module mkNocNiTb(Empty);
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

  // 2. FlooNoC Dual-Channel Wide (128b) + Narrow (64b) MemIf over 2x2 Torus
  Torus#(2, 2) torusTopo = Torus;
  VcNetwork#(4, 4, 64)  narrowNet <- mkVcNetwork(torusTopo, ArbRR, 4, False);
  VcNetwork#(4, 4, 128) wideNet   <- mkVcNetwork(torusTopo, ArbMatrix, 4, False);

  Vector#(1, AddrRule#(32)) memSam = newVector;
  memSam[0] = AddrRule { base: 32'h8000_0000, span: 32'h0001_0000, dest: 3 };

  NocMemWideNarrowInitiator#(32, 64, 4) mInit0 <- mkNocMemWideNarrowInitiator(0, 0, 0, memSam, 4);
  NocMemWideNarrowResponder#(32, 64, 4) mResp3 <- mkNocMemWideNarrowResponder(3, 2, 2, 4);

  mkConnection(mInit0.narrowTx, narrowNet.inject[0]); mkConnection(narrowNet.deliver[0], mInit0.narrowRx);
  mkConnection(mInit0.wideTx,   wideNet.inject[0]);   mkConnection(wideNet.deliver[0],   mInit0.wideRx);
  mkConnection(mResp3.narrowTx, narrowNet.inject[3]); mkConnection(narrowNet.deliver[3], mResp3.narrowRx);
  mkConnection(mResp3.wideTx,   wideNet.inject[3]);   mkConnection(wideNet.deliver[3],   mResp3.wideRx);
  mkTieOffFlitPort(narrowNet.inject[1], narrowNet.deliver[1]);
  mkTieOffFlitPort(narrowNet.inject[2], narrowNet.deliver[2]);
  mkTieOffFlitPort(wideNet.inject[1],   wideNet.deliver[1]);
  mkTieOffFlitPort(wideNet.inject[2],   wideNet.deliver[2]);

  // Backing 8-word 64-bit MemTarget supporting bursts at node 3.
  Vector#(8, Reg#(Bit#(64))) ram <- replicateM(mkReg(64'h0));
  Reg#(Bool)            mBusy   <- mkReg(False);
  Reg#(Bool)            mIsRead <- mkReg(False);
  Reg#(Bit#(3))         mIdx    <- mkReg(0);
  Reg#(Bit#(8))         mLeft   <- mkReg(0);
  Reg#(Bit#(4))         mId     <- mkReg(0);
  Reg#(Bool)            mRspV   <- mkReg(False);
  Reg#(MemRsp#(64, 4))  mRspX   <- mkReg(unpack(0));
  Wire#(Bool)               mInV <- mkDWire(False);
  Wire#(MemReq#(32, 64, 4)) mInR <- mkDWire(unpack(0));

  rule mem_step;
    if (mBusy && mIsRead) begin
      Bool lastB = (mLeft == 0);
      mRspV <= True;
      mRspX <= MemRsp { rdata: ram[mIdx], err: False, last: lastB, id: mId, excl: False };
      if (lastB) mBusy <= False;
      else begin
        mIdx  <= mIdx + 1;
        mLeft <= mLeft - 1;
      end
    end else if (mInV) begin
      Bit#(3) wi = mInR.addr[5:3];
      if (mInR.write) begin
        Vector#(8, Bit#(8)) cur = unpack(ram[wi]);
        Vector#(8, Bit#(8)) nw  = unpack(mInR.wdata);
        Vector#(8, Bit#(8)) nxt = newVector;
        for (Integer b = 0; b < 8; b = b + 1)
          nxt[b] = (mInR.wstrb[b] == 1) ? nw[b] : cur[b];
        ram[wi] <= pack(nxt);
        if (mInR.last) begin
          mRspV <= True;
          mRspX <= MemRsp { rdata: 0, err: False, last: True, id: mInR.id, excl: False };
        end else begin
          mRspV <= False;
        end
      end else begin
        Bool lastB = (mInR.len == 0);
        mRspV <= True;
        mRspX <= MemRsp { rdata: ram[wi], err: False, last: lastB, id: mInR.id, excl: False };
        if (!lastB) begin
          mBusy   <= True;
          mIsRead <= True;
          mIdx    <= wi + 1;
          mLeft   <= mInR.len - 1;
          mId     <= mInR.id;
        end
      end
    end else begin
      mRspV <= False;
    end
  endrule

  MemTarget#(32, 64, 4) ramTgt = (interface MemTarget;
    method Action req(Bool valid, MemReq#(32, 64, 4) r);
      mInV <= valid;
      mInR <= r;
    endmethod
    method Bool           ready    = !mBusy;
    method Bool           rspValid = mRspV;
    method MemRsp#(64, 4) rsp      = mRspX;
  endinterface);
  mkMemPipe(mResp3.mgr, ramTgt);

  // 3. Wormhole Stream NI over P2P
  VcNetwork#(2, 2, 64) sNet <- mkVcNetwork(P2P, ArbRR, 2, False);
  WormholeStreamNi st0 <- mkWormholeStreamNi(0, 1, 0, 0, 1, 4);
  WormholeStreamNi st1 <- mkWormholeStreamNi(1, 0, 0, 0, 1, 4);
  mkConnection(st0.nocTx, sNet.inject[0]); mkConnection(sNet.deliver[0], st0.nocRx);
  mkConnection(st1.nocTx, sNet.inject[1]); mkConnection(sNet.deliver[1], st1.nocRx);

  Reg#(UInt#(32)) cyc     <- mkReg(0);
  Reg#(Bool)      badReg0 <- mkReg(False);
  Reg#(Bool)      badReg3 <- mkReg(False);
  Reg#(Bool)      badMem  <- mkReg(False);
  Reg#(Bool)      badSt   <- mkReg(False);
  rule tick;
    cyc <= cyc + 1;
    if (cyc > 6000) begin
      $display("FAILED noc_ni TIMEOUT at cycle %0d", cyc);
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

  // ---- FlooNoC Dual-Channel MemIf Sequence ----
  Reg#(UInt#(4)) mStep <- mkReg(0);
  Reg#(Bool)     mIss  <- mkReg(False);
  Reg#(UInt#(2)) mRdIdx <- mkReg(0);

  rule mem_drv;
    Bool v = (mStep < 5) && !mIss;
    MemReq#(32, 64, 4) q = defaultMemReq(32'h8000_0000, False, 0, 8'hFF);
    case (mStep)
      0: begin // 1-beat write at word 0
           q = defaultMemReq(32'h8000_0000, True, 64'h11223344_55667788, 8'hFF);
           q.size = 3; q.id = 4'h2;
         end
      1: begin // 2-beat burst write beat 0 at word 1
           q = defaultMemReq(32'h8000_0008, True, 64'hCAFEBABE_01020304, 8'hFF);
           q.len = 1; q.size = 3; q.last = False; q.id = 4'h5;
         end
      2: begin // 2-beat burst write beat 1
           q = defaultMemReq(32'h8000_0010, True, 64'hDEADBEEF_778899AA, 8'h0F);
           q.len = 1; q.size = 3; q.last = True; q.id = 4'h5;
         end
      3: begin // 2-beat burst read from word 1..2
           q = defaultMemReq(32'h8000_0008, False, 0, 0);
           q.len = 1; q.size = 3; q.last = True; q.id = 4'h7;
         end
      4: begin // Unmapped access error
           q = defaultMemReq(32'hFFFF_0000, False, 0, 0);
           q.size = 3; q.last = True; q.id = 4'h9;
         end
    endcase
    mInit0.tgt.req(v, q);
    Bool     nextIss   = mIss;
    UInt#(4) nextStep  = mStep;
    UInt#(2) nextRdIdx = mRdIdx;
    if (v && mInit0.tgt.ready) begin
      if (mStep == 1)
        nextStep = 2; // immediate next write beat while staying in MI_STREAM_WDATA!
      else
        nextIss = True;
    end
    if (mInit0.tgt.rspValid) begin
      let x = mInit0.tgt.rsp;
      Bool err = False;
      case (mStep)
        0: begin if (x.err || !x.last || x.id != 4'h2) err = True; nextIss = False; nextStep = 1; end
        2: begin if (x.err || !x.last || x.id != 4'h5) err = True; nextIss = False; nextStep = 3; end
        3: begin
             if (mRdIdx == 0) begin
               if (x.err || x.last || x.id != 4'h7 || x.rdata != 64'hCAFEBABE_01020304) err = True;
               nextRdIdx = 1;
             end else begin
               if (x.err || !x.last || x.id != 4'h7 || x.rdata[31:0] != 32'h778899AA) err = True;
               nextIss  = False;
               nextStep = 4;
             end
           end
        4: begin if (!x.err || !x.last) err = True; nextIss = False; nextStep = 5; end
      endcase
      if (err) badMem <= True;
    end
    mIss   <= nextIss;
    mStep  <= nextStep;
    mRdIdx <= nextRdIdx;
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

  rule finish (rStep0 == 5 && rStep3 == 1 && mStep == 5 && sRx == 4);
    Bool anyBad = badReg0 || badReg3 || badMem || badSt;
    if (anyBad) begin
      $display("FAILED noc_ni data/protocol check failed reg0=%0d reg3=%0d mem=%0d st=%0d cycle %0d",
               badReg0, badReg3, badMem, badSt, cyc);
      $finish(1);
    end
    $display("PASS noc_ni: RegIf SAM+strobes+err, FlooNoC Narrow(64b)+Wide(128b) burst R/W, and Wormhole Stream NI passed in %0d cycles", cyc);
    $finish(0);
  endrule
endmodule

endpackage
