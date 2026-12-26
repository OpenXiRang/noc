<div align="center">

<h1>noc</h1>

<a href="https://github.com/OpenXiRang/xrspec"><img alt="spec" src="https://img.shields.io/badge/spec-v2.0.0-2E3440?style=flat-square"></a>
<img alt="lang" src="https://img.shields.io/badge/lang-BH+BSV-4C6A92?style=flat-square">
<a href="LICENSE-MIT"><img alt="MIT" src="https://img.shields.io/badge/MIT-5E81AC?style=flat-square"></a>
<a href="LICENSE-APACHE"><img alt="Apache-2.0" src="https://img.shields.io/badge/Apache--2.0-6D8CB5?style=flat-square"></a>
<a href="LICENSE-MULAN"><img alt="MulanPSL-2.0" src="https://img.shields.io/badge/MulanPSL--2.0-8FC6D6?style=flat-square"></a>

<sub>Unified multi-VC wormhole Network-on-Chip framework in Bluespec Haskell and SystemVerilog.</sub>

</div>

<hr>

<h3>Architecture</h3>

- **Wire & Arbiters (`NocTypes.bs`, `NocArb.bs`)**: canonical `FlitHdr` framing, `VNet` isolation, `QosClass`, round-robin, 4-level QoS, and tournament Matrix LRU arbiters.
- **Topologies (`Noc.bs`, `NocTopo.bs`)**: `Mesh`, `MeshYX`, `P2P`, `Line`, `UniRing`, `BiRing`, `Torus` (2D dateline VC reset/promotion), `Star5`, and CMesh helpers.
- **Credit-Based Routers (`NocRouter.bsv`)**: two-stage separable switch allocator with HoL-blocking immunity, wormhole locking, pipelined credit repeaters, and `Concentrator`.
- **Protocol NIs & GALS QoS (`NocNi.bsv`, `NocStream.bsv`, `NocAsyncTileNi.bsv`, `TokenBucketQos.bs`)**: `RegTarget`/`RegManager` SAM initiator/responder, dual-channel Narrow (64b) + Wide (128b) `MemIf` bridge, multi-beat wormhole `Stream` NI, GALS async tile NI, and token-bucket QoS shaper.
- **Specification**: see [docs/SPEC.md](docs/SPEC.md).

<hr>

<h3>Usage</h3>

```console
$ ran lint noc
$ ran test noc
```

<hr>

<h3>License</h3>

Licensed under [MIT](LICENSE-MIT), [Apache-2.0](LICENSE-APACHE), or [MulanPSL-2.0](LICENSE-MULAN).
