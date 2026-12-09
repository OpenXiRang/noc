# OpenXiRang Unified Network-on-Chip Architecture Specification

Specification revision: `0.3`  
Primary implementation languages: Bluespec Haskell (`hwsrc/Noc.bs`, `hwsrc/NocTypes.bs`, `hwsrc/NocArb.bs`, `hwsrc/NocTopo.bs`) and Bluespec SystemVerilog (`hwsrc/NocRouter.bsv`, `hwsrc/NocNi.bsv`, `hwsrc/NocStream.bsv`)

---

## Layered Architecture

```
+-----------------------------------------------------------------------------+
| Layer 6  Verification        | SymbiYosys BMC (arb, route, credit, wormhole)|
+-----------------------------------------------------------------------------+
| Layer 5  Protocol NIs        | RegTarget/RegManager (64b SAM)               |
|                              | MemTarget/MemManager (FlooNoC 64b+128b split)|
|                              | StreamSnk/StreamSrc (wormhole Beat#(32,4))    |
+-----------------------------------------------------------------------------+
| Layer 4  Concentrator & Ep   | mkFlitEndpoint (per-VC/VNet non-HoL RX/TX)   |
|                              | mkConcentrator (CMesh N:1 mux/demux)         |
+-----------------------------------------------------------------------------+
| Layer 3  Switch & Flow Ctrl  | mkVcRouter (2-stage separable SA, wormhole)  |
|                              | FlitTx/FlitRx credit links, mkFlitPipelineLink|
+-----------------------------------------------------------------------------+
| Layer 2  Arbitration (BH)    | fixedPick, rrPick, qosPick, matrixPick/Upd   |
+-----------------------------------------------------------------------------+
| Layer 1  Topology & Wire(BH) | Mesh, MeshYX, P2P, Line, UniRing, BiRing,    |
|                              | Torus, Star5; FlitHdr, Flit#(fw), Credit     |
+-----------------------------------------------------------------------------+
```

Legacy single-flit interfaces in `Noc.bs` (`Topology`, `Mesh`, `P2P`, `Line`, `mkRouter`, `mkNetwork`) and `NocStream.bsv` (`mkNocPortToStream`, `mkRingVc`) remain 100% source- and pin-compatible for `to2610-noc` (`box/NocBox.bsv`) and `soc-noc`.

---

## Wire Protocol and Bit-Level Framing

### Flit Packet Wrapper (`Flit fw`)

| Field | Type | Width | Description |
| :--: | :--: | :--: | :--: |
| `kind` | `FlitKind` | 2 | `FlitHead`, `FlitBody`, `FlitTail`, `FlitSingle` |
| `vc` | `UInt 4` | 4 | Physical virtual-channel index (`0..15`) |
| `vnet` | `UInt 2` | 2 | End-to-end logical virtual network (`VnReq=0`, `VnRsp=1`, `VnCoh=2`, `VnWide=3`) |
| `qos` | `UInt 2` | 2 | Priority class (`QosLow=0`, `QosNorm=1`, `QosHigh=2`, `QosRt=3`) |
| `payload` | `Bit fw` | `fw` | User flit payload (`fw >= 32`); `FlitHead`/`FlitSingle` anchor `FlitHdr` in `[31:0]` |

### Canonical 32-bit Header (`FlitHdr`, Anchored at `payload[31:0]`)

| Bit Range | Field | Width | Description |
| :--: | :--: | :--: | :--: |
| `[31:24]` | `dest` | 8 | Target endpoint or router identifier |
| `[23:16]` | `src` | 8 | Source endpoint identifier for responses |
| `[15:14]` | `vnet` | 2 | Logical virtual network class |
| `[13:12]` | `qos` | 2 | Quality-of-service class |
| `[11:6]` | `txnId` | 6 | Transaction identifier |
| `[5:2]` | `opcode` | 4 | Protocol opcode, byte mask, or error/excl flags |
| `[1:0]` | `rsvd` | 2 | Reserved / protocol metadata (`lock`, `write`) |

### Credit Return Contract (`FlitTx` / `FlitRx`)

Each unidirectional channel pairs registered forward signals (`valid`, `flit`) with registered backward credit signals (`creditValid`, `creditVc`). Upstream initial credit equals `bufDepth >= 2`.

Invariant across every channel and optional `mkFlitPipelineLink`:

`credits_upstream(vc) + in_flight_fwd(vc) + occupancy(inBuf[vc]) + in_flight_bwd_cred(vc) == bufDepth`

Dequeueing at downstream returns exactly one credit on `(creditValid, creditVc)`. Multi-VC endpoints (`mkFlitEndpoint`) accumulate concurrent multi-VC dequeues in `rxPendCred` so zero credit tokens are lost.

### NI Protocol Wire Mappings

1. **Neutral Register (`RegIf` / `RegTarget` / `RegManager`, `fw = 64`)**
   - Request on `VnReq`:
     - `FlitHead`: `{ addr[31:0], packHdr(dest, src, VnReq, qos, txnId, {3'b0, write}, 0) }`
     - `FlitTail`: `{ 27'd0, write, wstrb[3:0], wdata[31:0] }`
   - Response on `VnRsp`:
     - `FlitSingle`: `{ rdata[31:0], packHdr(reqHdr.src, myId, VnRsp, reqHdr.qos, reqHdr.txnId, {3'b0, err}, 0) }`
   - Unmapped addresses (`matchAddrRule == Nothing`) return `regErr` locally without entering the fabric.

2. **FlooNoC Dual-Channel Split (`MemIf#(32, 64, 4)` over Narrow 64b + Wide 128b)**
   - **Narrow Control Channel (`fw = 64`)**: carries 2-flit request metadata (`FlitHead`: `{addr, hdr}`, `FlitTail`: `{id, amo[4], cache, prot, burst, size, len}` on `VnReq`) and 1-flit write acknowledgements (`FlitSingle` on `VnRsp`, `opcode = {excl, err}`).
   - **Wide Data Channel (`fw = 128`)**: carries write data bursts on `VnWide` (`[31:0]=whdr`, `[95:32]=wdata`, `[103:96]=wstrb`) and read response bursts on `VnRsp` (`[31:0]=rhdr`, `[95:32]=rdata`, `[96]=err`, `[97]=excl`, `[101:98]=id`). Control latency stays decoupled from 64-bit bulk transfers.

3. **Wormhole Stream NI (`StreamSnk#(32, 4)` / `StreamSrc#(32, 4)`, `fw = 64`)**
   - Single-beat packets map to `FlitSingle` with `data` in `[63:32]` and `keep` in `FlitHdr.opcode`.
   - Multi-beat packets frame `FlitHead -> FlitBody* -> FlitTail` without extra header overhead.

---

## Deadlock-Freedom Guarantee Matrix

| Topology | Minimal Physical VCs / VNet | Routing Function | Channel Dependency Graph Proof |
| :--: | :--: | :--: | :--: |
| `P2P` | 1 | Direct `East` / `West` | Single hop per direction; acyclic |
| `Line n` | 1 | Monotonic X DOR | Monotonically increasing/decreasing node index; acyclic |
| `Mesh w h` | 1 | XY DOR | `(X) -> (Y) -> Local`; `turnAllowedXY` forbids `N/S -> E/W` |
| `MeshYX w h` | 1 | YX DOR | `(Y) -> (X) -> Local`; dual turn prohibition |
| `Star5` | 1 | Hub-and-Spoke | Spoke -> Hub -> Spoke (max 2 hops); acyclic directed tree |
| `UniRing n` | 2 | Clockwise `East` + Dateline | `(East, even) < (East, odd)` promoted across `n-1 -> 0` wrap |
| `BiRing n` | 2 | Shortest CW/CCW + Dateline | Disjoint CW & CCW sub-graphs, each promoted once across wrap |
| `Torus w h` | 2 | Shortest XY DOR + Per-Dim Dateline | `datelineReset` entering Y + `datelinePromote` on wraps: `(X,0)<(X,1)<(Y,0)<(Y,1)<Local` |

Protocol-level request-response cycles are eliminated by assigning disjoint virtual networks (`VnReq=0`, `VnRsp=1`, `VnCoh=2`, `VnWide=3`) mapped via `vnetBaseVc` to non-overlapping VC pairs `(2v, 2v+1)` or separate physical VCs (`reqVc=0`, `rspVc=1` on 1-VC meshes).

---

## Open-Source Reference Feature Comparison

| Capability | OpenXiRang `noc` | PULP FlooNoC | Chipyard Constellation | BookSim2 | OpenPiton |
| :--: | :--: | :--: | :--: | :--: | :--: |
| Credit Flow Control | Yes (lossless + pipeline repeater) | Yes | Yes | Yes | Credit-based |
| Multi-VC Wormhole Non-HoL | Yes (`mkVcRouter`, 2-stage SA) | Narrow+Wide wormhole | Configurable VCs | Full simulator | 3 physical networks |
| Wide / Narrow Split NI | Yes (`64b` ctrl + `128b` data) | Signature feature | AXI4/TL converters | No | No |
| Parameterized Topologies | `VcTopology` typeclass (8 instances) | Mesh / BiCoM | Generator topologies | Multiple | 2D Mesh |
| Arbiter Suite | `RR`, `QoS (4-level)`, `Matrix LRU` | RR / fixed | Matrix / RR | Matrix / iSLIP | RR |
| Concentrated Mesh | Yes (`mkConcentrator`) | Limited | Yes | Yes | No |
| Formal BMC Proofs | 4 SBY properties (`formal_noc`) | External | Partial assertions | No | Formalized subsets |

---

## Extending the Framework

1. **Custom Topology**: Declare a type in BH or BSV, implement `Topology` (`nodes`, `step`, `neighbour`) and `VcTopology` (`vcStep`, `minVcs`, `maxHops`), and pass a value of that type directly to `mkVcRouter` or `mkVcNetwork`.
2. **Custom Protocol NI**: Instantiate `mkFlitEndpoint(bufDepth)` and connect `nocTx` / `nocRx` to `VcNetwork`, using dedicated `getVnet[vn]` ports so concurrent virtual networks remain deadlock-free even across dateline-promoted topologies.
