package NocFormalTop;

import Vector::*;
import Noc::*;
import NocTypes::*;

interface NocFormalIfc;
  (* always_ready *) method UInt#(4) vcReqBase;
  (* always_ready *) method UInt#(4) vcRspBase;
  (* always_ready *) method UInt#(4) vcCohBase;
  (* always_ready *) method UInt#(4) promoteVc(UInt#(4) vc);
  (* always_ready *) method UInt#(4) resetVc(UInt#(4) vc);
  (* always_ready *) method Bool     allowXY(Bit#(3) inD, Bit#(3) outD);
  (* always_ready *) method Bit#(32) roundtripHdr(Bit#(32) raw);
  (* always_ready *) method Bit#(9)  routeAddr(Bit#(32) addr);
endinterface

(* synthesize *)
module mkNocFormalTop(NocFormalIfc);
  Vector#(2, AddrRule#(32)) sam = cons(
    AddrRule { base: 32'h1000_0000, span: 32'h0000_1000, dest: 1 },
    cons(AddrRule { base: 32'h2000_0000, span: 32'h0000_1000, dest: 2 }, nil));

  method UInt#(4) vcReqBase = vnetBaseVc(vnetToUInt(VnReq));
  method UInt#(4) vcRspBase = vnetBaseVc(vnetToUInt(VnRsp));
  method UInt#(4) vcCohBase = vnetBaseVc(vnetToUInt(VnCoh));
  method UInt#(4) promoteVc(UInt#(4) vc) = datelinePromote(vc);
  method UInt#(4) resetVc(UInt#(4) vc)   = datelineReset(vc);
  method Bool     allowXY(Bit#(3) inD, Bit#(3) outD) = turnAllowedXY(unpack(inD), unpack(outD));
  method Bit#(32) roundtripHdr(Bit#(32) raw) = packHdr(unpackHdr(raw));
  method Bit#(9)  routeAddr(Bit#(32) addr) = pack(matchAddrRule(sam, addr));
endmodule

endpackage
