package Probe;

import Noc::*;

(* synthesize *)
module mkMeshProbe(Network#(4, 32));
  Mesh#(2, 2) topo = Mesh;
  let n <- mkNetwork(topo);
  return n;
endmodule

endpackage
