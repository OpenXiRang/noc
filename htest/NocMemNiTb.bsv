package NocMemNiTb;

import Vector::*;
import MemIf::*;
import Connectable::*;
import Noc::*;
import NocTypes::*;
import NocTopo::*;
import NocRouter::*;
import NocNi::*;

(* synthesize *)
module mkNocMemNiTb(Empty);
  // FlooNoC Dual-Channel Wide (128b) + Narrow (64b) MemIf over 2x2 Torus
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

  Reg#(UInt#(32)) cyc    <- mkReg(0);
  Reg#(Bool)      badMem <- mkReg(False);
  rule tick;
    cyc <= cyc + 1;
    if (cyc > 6000) begin
      $display("FAILED noc_mem_ni TIMEOUT at cycle %0d", cyc);
      $finish(1);
    end
  endrule

  Reg#(UInt#(4)) mStep  <- mkReg(0);
  Reg#(Bool)     mIss   <- mkReg(False);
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
        nextStep = 2; // immediate next write beat while staying in MI_STREAM_WDATA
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

  rule finish (mStep == 5);
    if (badMem) begin
      $display("FAILED noc_mem_ni data/protocol check failed at cycle %0d", cyc);
      $finish(1);
    end
    $display("PASS noc_mem_ni: FlooNoC Narrow(64b)+Wide(128b) burst R/W and error check passed in %0d cycles", cyc);
    $finish(0);
  endrule
endmodule

endpackage
