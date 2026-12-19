package NocAsyncTileNi;

import Clocks::*;

// GALS per-tile async clock-domain Network Interface wrapper crossing flits safely via SyncFIFO.
interface NocAsyncTileNiIfc#(numeric type fw);
  method Action     tileEnq(Bit#(fw) flit);
  method Bool       tileNotFull;
  method Bit#(fw)   routerFirst;
  method Bool       routerNotEmpty;
  method Action     routerDeq;
  method Action     routerEnq(Bit#(fw) flit);
  method Bool       routerNotFull;
  method Bit#(fw)   tileFirst;
  method Bool       tileNotEmpty;
  method Action     tileDeq;
endinterface

module mkNocAsyncTileNi#(Clock tileClk, Reset tileRst, Clock nocClk, Reset nocRst)(NocAsyncTileNiIfc#(fw));
  SyncFIFOIfc#(Bit#(fw)) txQ <- mkSyncFIFO(4, tileClk, tileRst, nocClk);
  SyncFIFOIfc#(Bit#(fw)) rxQ <- mkSyncFIFO(4, nocClk, nocRst, tileClk);

  method Action   tileEnq(Bit#(fw) flit)   = txQ.enq(flit);
  method Bool     tileNotFull              = txQ.notFull;
  method Bit#(fw) routerFirst              = txQ.first;
  method Bool     routerNotEmpty           = txQ.notEmpty;
  method Action   routerDeq                = txQ.deq;
  method Action   routerEnq(Bit#(fw) flit) = rxQ.enq(flit);
  method Bool     routerNotFull            = rxQ.notFull;
  method Bit#(fw) tileFirst                = rxQ.first;
  method Bool     tileNotEmpty             = rxQ.notEmpty;
  method Action   tileDeq                  = rxQ.deq;
endmodule

endpackage
