# Changelog

## [0.21.0](https://github.com/www-zaq-ai/zaq/compare/v0.20.2...v0.21.0) (2026-12-29)


### Features

* **routing:** introduce workflow-based message routing (downtime required) ([#1054](https://github.com/www-zaq-ai/zaq/issues/1054)) ([6e80d35](https://github.com/www-zaq-ai/zaq/commit/6e80d350315e673c7ab2ed8d9e11637a42c0f753))
* **workflows:** add ephemeral execution mode ([#1046](https://github.com/www-zaq-ai/zaq/issues/1046)) ([0c18db3](https://github.com/www-zaq-ai/zaq/commit/0c18db3e1c1dd5ec9a9e63021a943cbdffac9b47))
* **workflows:** support nested conditions and clean up chat ingress ([#1051](https://github.com/www-zaq-ai/zaq/issues/1051)) ([6bd9952](https://github.com/www-zaq-ai/zaq/commit/6bd99526b6f0e93c6b683f218de127fc38933c95))

## [0.20.2](https://github.com/www-zaq-ai/zaq/compare/v0.20.1...v0.20.2) (2026-12-24)


### Bug Fixes

* **channels:** correct Telegram threads attribution and store reply message IDs in transcripts ([#1047](https://github.com/www-zaq-ai/zaq/issues/1047)) ([db34a17](https://github.com/www-zaq-ai/zaq/commit/db34a170c142835693989ef72e8ffd56b074e6e9))

## [0.20.1](https://github.com/www-zaq-ai/zaq/compare/v0.20.0...v0.20.1) (2026-12-22)


### Bug Fixes

* **channels:** deliver Telegram replies to their original topic ([#1045](https://github.com/www-zaq-ai/zaq/issues/1045)) ([48704a1](https://github.com/www-zaq-ai/zaq/commit/48704a1ca34620a9c59a706e018d873975015f14))
* **endpoint:** serve fingerprinted favicon assets ([#1043](https://github.com/www-zaq-ai/zaq/issues/1043)) ([b3d0755](https://github.com/www-zaq-ai/zaq/commit/b3d075537196457cc0d540ebe489922e262fee42))
* **widget:** require an authentication key before enabling ([#1041](https://github.com/www-zaq-ai/zaq/issues/1041)) ([3a83c31](https://github.com/www-zaq-ai/zaq/commit/3a83c31f75ab278481ff714be2ec6492aef4e963))

## [0.20.0](https://github.com/www-zaq-ai/zaq/compare/v0.19.2...v0.20.0) (2026-12-21)


### Features

* **agent:** add prompt-guided image transcription ([#1011](https://github.com/www-zaq-ai/zaq/issues/1011)) ([984bb6a](https://github.com/www-zaq-ai/zaq/commit/984bb6a5048a82d188bc4b7aba44c508d46866f6))
* **agent:** add shared audio transcription ([#996](https://github.com/www-zaq-ai/zaq/issues/996)) ([50004a2](https://github.com/www-zaq-ai/zaq/commit/50004a2567feafc0e930927a5dda3a27b7dfa773))
* **agent:** expose person notifications with JSON-compatible schemas ([#995](https://github.com/www-zaq-ai/zaq/issues/995)) ([d082d75](https://github.com/www-zaq-ai/zaq/commit/d082d755b44c5cc1ec98aa7e2f80f8356160ee60))
* **agent:** forward Record attachments to workflow agents ([#980](https://github.com/www-zaq-ai/zaq/issues/980)) ([4cce835](https://github.com/www-zaq-ai/zaq/commit/4cce8355d260ef25c3f159e3ddf2ef29f7316d24))
* **agent:** granular token budget ([#992](https://github.com/www-zaq-ai/zaq/issues/992)) ([7902315](https://github.com/www-zaq-ai/zaq/commit/79023150c0b43ebeb0eb912e410564a888e8083a))
* **agent:** manage browser sessions across request lifecycles ([#1022](https://github.com/www-zaq-ai/zaq/issues/1022)) ([3d45b01](https://github.com/www-zaq-ai/zaq/commit/3d45b016665ca3d1603e34f973ecb0a7fc82aa13))
* **agent:** support trusted file Records and provider limits in audio transcription ([#1002](https://github.com/www-zaq-ai/zaq/issues/1002)) ([5770825](https://github.com/www-zaq-ai/zaq/commit/57708257cd9699391e60dbdb950eda47bb146c51))
* **channels:** admit Telegram bot replies once per connector ([#998](https://github.com/www-zaq-ai/zaq/issues/998)) ([ff7f4c5](https://github.com/www-zaq-ai/zaq/commit/ff7f4c55d7026a767de70662cfa4c227b44917bc))
* **channels:** expose email and web widget capabilities in back office ([#956](https://github.com/www-zaq-ai/zaq/issues/956)) ([f736652](https://github.com/www-zaq-ai/zaq/commit/f736652a1a982bf08e2ac8773f24921329d59d26))
* **ci:** publish dashboard and optimize shadow selection ([#1039](https://github.com/www-zaq-ai/zaq/issues/1039)) ([3f3495b](https://github.com/www-zaq-ai/zaq/commit/3f3495b2663c8e35c6d7f72bd706880e743305b2))
* **extension:** add Back Office Gateway enrollment ([#985](https://github.com/www-zaq-ai/zaq/issues/985)) ([bcfddd1](https://github.com/www-zaq-ai/zaq/commit/bcfddd1d3087274d6b0cabdf1bb7c1841ca228f6))
* **extension:** add gateway health and negotiated Action exchange ([#941](https://github.com/www-zaq-ai/zaq/issues/941)) ([f764393](https://github.com/www-zaq-ai/zaq/commit/f764393307fbe5295cd22d40f80860918e80ef33))
* **extension:** expose gateway configuration and private settings ([#979](https://github.com/www-zaq-ai/zaq/issues/979)) ([970b3d2](https://github.com/www-zaq-ai/zaq/commit/970b3d2750a43ad6b09109fd95e271446c114765))
* **extension:** support custom HTTP authorization ([#982](https://github.com/www-zaq-ai/zaq/issues/982)) ([2f0a914](https://github.com/www-zaq-ai/zaq/commit/2f0a914fbb4b5d87783ccad8563d3dd2ef7206d4))
* **extension:** support manual gateway enrollment ([#986](https://github.com/www-zaq-ai/zaq/issues/986)) ([7a40033](https://github.com/www-zaq-ai/zaq/commit/7a40033f0541cd49479231a142ab7ad5b6dd8781))
* **extension:** use managed Gateway TLS and show version on Add-ons ([#974](https://github.com/www-zaq-ai/zaq/issues/974)) ([e67eaec](https://github.com/www-zaq-ai/zaq/commit/e67eaecd91e1647ea450a89200c7f323d6c71cb2))
* http action raw response ([#942](https://github.com/www-zaq-ai/zaq/issues/942)) ([bf0b55a](https://github.com/www-zaq-ai/zaq/commit/bf0b55a997f515c75edc3f0bad68a00d690f8067))
* **ingestion:** add chunking and embedding actions ([#966](https://github.com/www-zaq-ai/zaq/issues/966)) ([f30bab9](https://github.com/www-zaq-ai/zaq/commit/f30bab97cd4a1d14c0120f7c1b7e55a69ce2b0a3))
* **ingestion:** align paginated document browsing ([#1026](https://github.com/www-zaq-ai/zaq/issues/1026)) ([0884216](https://github.com/www-zaq-ai/zaq/commit/0884216e0848ec9bd1c5b35dab077f8cefa89166))
* **ingestion:** convert downloaded documents to Markdown ([#965](https://github.com/www-zaq-ai/zaq/issues/965)) ([e5a075b](https://github.com/www-zaq-ai/zaq/commit/e5a075b311eacb1e54f433d6e5a91273135cfd82))
* **ingestion:** describe embedded Office images ([#1005](https://github.com/www-zaq-ai/zaq/issues/1005)) ([61deed6](https://github.com/www-zaq-ai/zaq/commit/61deed654a751f1bcdd16d2434ce5ba0e51e148e))
* **ingestion:** store embedded chunks with refresh fencing ([#967](https://github.com/www-zaq-ai/zaq/issues/967)) ([5fc5599](https://github.com/www-zaq-ai/zaq/commit/5fc5599e72d8a466635c89556272dc98fcbd2e0f))
* **ingestion:** unify indexed chunk preparation and embedding responses ([#993](https://github.com/www-zaq-ai/zaq/issues/993)) ([ead7e0a](https://github.com/www-zaq-ai/zaq/commit/ead7e0a7bf7ac13ddf9217e5a33ea1ebf9c8c18a))
* issue 960 agent tools execution actor ([#961](https://github.com/www-zaq-ai/zaq/issues/961)) ([6e910e4](https://github.com/www-zaq-ai/zaq/commit/6e910e4ed2c64f8be3159951e631854e101ccdd3))
* **portal:** show username and live password guidance during connect ([#963](https://github.com/www-zaq-ai/zaq/issues/963)) ([8389c00](https://github.com/www-zaq-ai/zaq/commit/8389c00d94c718fc073a1f4d0917e35a644c3be4))
* **workflows:** support workflow context window ([#958](https://github.com/www-zaq-ai/zaq/issues/958)) ([ea75357](https://github.com/www-zaq-ai/zaq/commit/ea753571a793e6a9d70174655d6756fb20f943ae))


### Bug Fixes

* **agent:** enforce grants for scheduled actions ([#1030](https://github.com/www-zaq-ai/zaq/issues/1030)) ([24d7de1](https://github.com/www-zaq-ai/zaq/commit/24d7de13c83b4fe56fd78cc971b7618e6966fbb2))
* **agent:** guide resource query field selection ([#1013](https://github.com/www-zaq-ai/zaq/issues/1013)) ([9d2e633](https://github.com/www-zaq-ai/zaq/commit/9d2e63327cf94ebacd1a1ed2e93f63924e08e4bd))
* **agent:** preserve provider parameter key formats ([#1014](https://github.com/www-zaq-ai/zaq/issues/1014)) ([1870cf5](https://github.com/www-zaq-ai/zaq/commit/1870cf593f8ad749d4a5b274a3891205fc69fd28))
* **agent:** recover from unknown opaque aliases ([#1029](https://github.com/www-zaq-ai/zaq/issues/1029)) ([2df9de4](https://github.com/www-zaq-ai/zaq/commit/2df9de4ff8b24ab3d3d8e9a5cb990cec558a127b))
* **bo:** support dark mode across back-office surfaces ([#989](https://github.com/www-zaq-ai/zaq/issues/989)) ([8867a31](https://github.com/www-zaq-ai/zaq/commit/8867a3193334be981e3b0c84b52ca3e7c32417f8))
* **chat:** share finalized citations across BO and widget ([#1031](https://github.com/www-zaq-ai/zaq/issues/1031)) ([210bc58](https://github.com/www-zaq-ai/zaq/commit/210bc58f6750e5c5268babbf06f3ee2bbcc98c3a))
* **connect:** restore scheduled OAuth refresh in production ([#1038](https://github.com/www-zaq-ai/zaq/issues/1038)) ([975c5ab](https://github.com/www-zaq-ai/zaq/commit/975c5ab0a0b0565b1ab43f3e96bf8d4376c06341))
* **system:** enforce command timeouts despite output activity ([#997](https://github.com/www-zaq-ai/zaq/issues/997)) ([277d904](https://github.com/www-zaq-ai/zaq/commit/277d9048db970bf284b5f17f458551d52f40c727))
* **web:** declare icon links in root layout ([#1028](https://github.com/www-zaq-ai/zaq/issues/1028)) ([bfc2251](https://github.com/www-zaq-ai/zaq/commit/bfc22517e422f0a600ee6938c4afecff3b390d31))
* **workflows:** preserve settled approval snapshots ([#952](https://github.com/www-zaq-ai/zaq/issues/952)) ([c4261c2](https://github.com/www-zaq-ai/zaq/commit/c4261c2e667e14445e144a04edc467bb01f55008))
* **workflows:** propagate scoped runtime configuration ([#895](https://github.com/www-zaq-ai/zaq/issues/895)) ([#971](https://github.com/www-zaq-ai/zaq/issues/971)) ([5c9ac12](https://github.com/www-zaq-ai/zaq/commit/5c9ac12dbb28695c51dfe354789ad8657c942d2f))
* **workflows:** validate action execution with Jido ([#1032](https://github.com/www-zaq-ai/zaq/issues/1032)) ([98156c4](https://github.com/www-zaq-ai/zaq/commit/98156c4a46c6b5c8215e48e894970114ded823ec))

## [0.19.2](https://github.com/www-zaq-ai/zaq/compare/v0.19.1...v0.19.2) (2026-11-18)


### Bug Fixes

* **portal:** connect existing accounts during bootstrap ([#951](https://github.com/www-zaq-ai/zaq/issues/951)) ([712b538](https://github.com/www-zaq-ai/zaq/commit/712b538ab2211ed0972de95eabadd07a83436dbf))

## [0.19.1](https://github.com/www-zaq-ai/zaq/compare/v0.19.0...v0.19.1) (2026-11-17)

Recovery of the original `0.19.1` release, whose container builds failed because the Docker build context excluded the database TLS helper. The version remains `0.19.1`.

### Bug Fixes

* **database:** add verified TLS support for application connections ([#943](https://github.com/www-zaq-ai/zaq/issues/943)) ([721fb11](https://github.com/www-zaq-ai/zaq/commit/721fb112ab2186dcb4328406d50b991f35f94b60))
* **docker:** include the TLS helper in the build context and share bootstrap packaging inputs with a required CI check ([#947](https://github.com/www-zaq-ai/zaq/pull/947)) ([dacd91c](https://github.com/www-zaq-ai/zaq/commit/dacd91c74dfdd1e19f0adb9514daa6a3ad03aaab)).

### CI and Test Maintenance

* **ci:** run Chromium-only E2E in the merge queue while retaining all three browser engines on pull requests ([#945](https://github.com/www-zaq-ai/zaq/pull/945)) ([dd9ec6a](https://github.com/www-zaq-ai/zaq/commit/dd9ec6a87113e67ef221c4d73e60fa361893ac54)).
* **workflows:** stabilize Lua functional test budgets and assert persisted cascade success, preserving the production timeout default and dedicated timeout coverage ([#947](https://github.com/www-zaq-ai/zaq/pull/947)).

### Release Maintenance

* Record the original `0.19.1` version bump ([#946](https://github.com/www-zaq-ai/zaq/pull/946)) ([8b91bde](https://github.com/www-zaq-ai/zaq/commit/8b91bde3c0a6213f980ec780c0e753a69bd5ad34)).
* Complete this changelog with all changes since `v0.19.0`, including CI, test, and release maintenance omitted from the generated notes.

## [0.19.0](https://github.com/www-zaq-ai/zaq/compare/v0.18.0...v0.19.0) (2026-11-13)


### Features

* add configurable streamed message updates ([#911](https://github.com/www-zaq-ai/zaq/issues/911)) ([ddfbfd4](https://github.com/www-zaq-ai/zaq/commit/ddfbfd49c46e9f46b1113f5421c5b899f5f0b36c))
* agent model modalities ([#907](https://github.com/www-zaq-ai/zaq/issues/907)) ([fb9c66e](https://github.com/www-zaq-ai/zaq/commit/fb9c66e76f922c68be1e8ae943efb4f539a27d93))
* **agent:** add global decision evaluation ([#931](https://github.com/www-zaq-ai/zaq/issues/931)) ([9114c70](https://github.com/www-zaq-ai/zaq/commit/9114c702eccdb9440d3645dd55e3b10356c01b20))
* **agent:** bind selected answer roots before stream output [zaq-cbc.3] ([d7abf0b](https://github.com/www-zaq-ai/zaq/commit/d7abf0b00b1b2cc1c3b080e47ac705480d7b69b2))
* **agent:** preserve admitted execution through access loss ([5bdf04d](https://github.com/www-zaq-ai/zaq/commit/5bdf04dc937fce47f1fcbfa0b704bb0d96d964a0))
* **agent:** preserve model metadata on reload ([437798d](https://github.com/www-zaq-ai/zaq/commit/437798db38d26df58fd0e43480589eb30e8d75bb))
* **agent:** preserve reserved identity across response paths [zaq-cbc.4] ([f64e03c](https://github.com/www-zaq-ai/zaq/commit/f64e03cd5e35faf869880ab0112387d14f335ebf))
* **agent:** publish structured tool steps from canonical invocations [zaq-51k] ([8763d3b](https://github.com/www-zaq-ai/zaq/commit/8763d3bff33cca33b18c55c5f220117d742f183d))
* **agent:** steer authorized busy inputs without duplicate replies ([99f1cb8](https://github.com/www-zaq-ai/zaq/commit/99f1cb8970e7488e7bd8e5d787852516d25ecc98))
* **bo:** enable Jido Studio manually from telemetry settings ([1363859](https://github.com/www-zaq-ai/zaq/commit/13638594c8b913078a673af86fac173a1f6306d3))
* **channels:** add scoped widget integration (zaq-pkd) ([5394570](https://github.com/www-zaq-ai/zaq/commit/5394570634ed5e087d2d70ba4d012c87e0da0a42))
* **channels:** add widget configuration management (zaq-pkd.16) ([55b768a](https://github.com/www-zaq-ai/zaq/commit/55b768ab428156750e465e0325bbc86379ba6005))
* **channels:** configure widget JWT and cookie policy with live readiness ([d5d71d5](https://github.com/www-zaq-ai/zaq/commit/d5d71d505761e600248e941671ff543c5184ef6e))
* **channels:** define shared web contracts (zaq-pkd.2) ([c580fdd](https://github.com/www-zaq-ai/zaq/commit/c580fdd2d0e302edeef0b7491876b8f3dea7957b))
* **channels:** enrich widget identities with verified profiles ([814e3b1](https://github.com/www-zaq-ai/zaq/commit/814e3b117747a7b4960bbfe7927cf55f24e2ea6e))
* **channels:** improve widget configuration validation and setup UX ([5e0a0f0](https://github.com/www-zaq-ai/zaq/commit/5e0a0f0522afa957d2840f7c634dba4ca048822c))
* **channels:** integrate supervised widget runtime and scoped transport ([b49a9ea](https://github.com/www-zaq-ai/zaq/commit/b49a9ea9293eca1581e426cf4f0c5ac0433347d2))
* **channels:** normalize WebBridge delivery (zaq-pkd.4) ([7b8f9f0](https://github.com/www-zaq-ai/zaq/commit/7b8f9f091ab099e57ade12a76d0d65efd93b8293))
* **channels:** reconcile data-source watches on archive (zaq-emb.22) ([bea3f4a](https://github.com/www-zaq-ai/zaq/commit/bea3f4ac39345b74cd6f5a380d870d8c1c8f1242))
* **channels:** route shared WebBridge ingress (zaq-pkd.3) ([fd96ca7](https://github.com/www-zaq-ai/zaq/commit/fd96ca7b10d73ce87d3fcc58b4b040267984fc43))
* **channels:** scope communication connectors and email account routing ([2158426](https://github.com/www-zaq-ai/zaq/commit/2158426426ae542ce081890693513b3c5aed8550))
* **channels:** scope data-source watches to connectors (zaq-emb.21) ([cd71856](https://github.com/www-zaq-ai/zaq/commit/cd718561719b104ba29c6eaf9b0cc127a31cfbb5))
* **channels:** stamp fail-closed history kind (zaq-emb.14.2.1) ([2fc61f9](https://github.com/www-zaq-ai/zaq/commit/2fc61f9ce8877b526a634a2b001322a607acb17f))
* **channels:** synchronize widget messages across sessions ([a41a132](https://github.com/www-zaq-ai/zaq/commit/a41a132dbf97babdcbd9b7f4b99ddecbfa9cf396))
* **chat:** preserve tool activity across live and restored history [zaq-v99] ([d237356](https://github.com/www-zaq-ai/zaq/commit/d237356894fed1d5c121835770ad26a3de925ba7))
* **connect:** add device protocol and shared OAuth binding [zaq-p8t.1] ([06f264e](https://github.com/www-zaq-ai/zaq/commit/06f264e4bc565e03965c6e62d774500c28bbf1e8))
* **connect:** orchestrate temporary device sign-in attempts [zaq-p8t.2] ([5dff855](https://github.com/www-zaq-ai/zaq/commit/5dff85505f38a753a3069d2b9d6ce17b8d079969))
* **contracts:** define assistant correlation and outcome facts [zaq-cbc.1] ([2d3f5ee](https://github.com/www-zaq-ai/zaq/commit/2d3f5ee72dec814c70e21e4cfc8910fc50d0e955))
* **credentials:** add device sign-in to BO and People modals [zaq-p8t.3] ([0e7ca90](https://github.com/www-zaq-ai/zaq/commit/0e7ca90a11ba8425bd7a168920922133e5f99023))
* **engine:** add authorized canonical transcript API (zaq-emb.3.2) ([d658180](https://github.com/www-zaq-ai/zaq/commit/d6581800d0d42738ac5d3ec8e3c9e9bd7235395d))
* **engine:** add canonical transcript storage schema (zaq-emb.3.1) ([9aaf1cb](https://github.com/www-zaq-ai/zaq/commit/9aaf1cb8fc96c1062e37366173d87de37303423a))
* **engine:** define typed channel history strategies (zaq-emb.14.1) ([58f760a](https://github.com/www-zaq-ai/zaq/commit/58f760a0bf8189fd229b9b59bbbf28f6b0b4d680))
* **engine:** reserve immutable root answer identities [zaq-cbc.2] ([4cfbd20](https://github.com/www-zaq-ai/zaq/commit/4cfbd2074fd9d0e3f174284f76f4202ff69e2959))
* **engine:** separate private execution records (zaq-emb.3.3) ([a36ca0e](https://github.com/www-zaq-ai/zaq/commit/a36ca0eea5e853b754b477f1dd5e7205f009bdb1))
* **history:** add authorized fixed-cursor association deltas ([f120a65](https://github.com/www-zaq-ai/zaq/commit/f120a65efeae4ddd0038ff7a88550216a9e43685))
* **history:** add durable, authorized multi-connector channel history ([450742b](https://github.com/www-zaq-ai/zaq/commit/450742b872c2ca5d7c414689d0478b90a55a1743)), closes [#768](https://github.com/www-zaq-ai/zaq/issues/768)
* **history:** add scoped conversation and permission foundations ([9b7c67d](https://github.com/www-zaq-ai/zaq/commit/9b7c67d4942898d7f6584ed2edb5d69bb26d98bb))
* **history:** add scoped conversation and permission foundations ([507ec43](https://github.com/www-zaq-ai/zaq/commit/507ec436a327d4d10fa2933c329a90fc90730e2a))
* **history:** authorize admission-bound canonical agent context ([2512a2c](https://github.com/www-zaq-ai/zaq/commit/2512a2cb219a5c84924eb62f6a02338b7d869d5f))
* **history:** cancel removed Person runtime incarnations ([2b485d6](https://github.com/www-zaq-ai/zaq/commit/2b485d621edadcad563e705e7e8ee71a6dfbba94))
* **history:** distinguish private input receipts from answer roots ([14e9880](https://github.com/www-zaq-ai/zaq/commit/14e98800576e3df6b4b555c23b581b979955d5dc))
* **history:** fence context cursor commits with incarnation leases ([00ae362](https://github.com/www-zaq-ai/zaq/commit/00ae36278f1798579888bea56770d89eb6cabf42))
* **history:** persist actual queued input consumption receipts ([17abbb8](https://github.com/www-zaq-ai/zaq/commit/17abbb8cc32f0ecb6dacab8b22a22da343e1f3c1))
* **history:** persist private root outcomes and canonical usage ([9196ac8](https://github.com/www-zaq-ai/zaq/commit/9196ac862dbc24731daa940223a809515019820b))
* **history:** refresh authorized context before internal model turns ([f4ebd83](https://github.com/www-zaq-ai/zaq/commit/f4ebd838c9dfc9718f6393c80b06daa6b3241d3e))
* **history:** show failed and unconfirmed channel answers ([#934](https://github.com/www-zaq-ai/zaq/issues/934)) ([64768dc](https://github.com/www-zaq-ai/zaq/commit/64768dc20da3d6a002103ea4e4e7d42a816edd4c))
* **history:** synchronize warm context after persisted outcomes ([e1b2f1c](https://github.com/www-zaq-ai/zaq/commit/e1b2f1c13e0f2b0ba085f113258252cecae51df7))
* **history:** verify native idle context application receipts ([1030b10](https://github.com/www-zaq-ai/zaq/commit/1030b109bd99c7eb6195a50dd9664883003a95fd))
* **knowledge:** compose search modes, reranking and chunk navigation ([#912](https://github.com/www-zaq-ai/zaq/issues/912)) ([b441f37](https://github.com/www-zaq-ai/zaq/commit/b441f3743fcca532a941e81a1ebe1c0b46327c0a))
* **markdown:** replace Earmark with sanitized MDEx rendering ([b0d92a8](https://github.com/www-zaq-ai/zaq/commit/b0d92a88b0e38fbf8fa29fc2d4bdcf242b9e0adb))
* **onboarding:** initialize the Small model for conversation titles ([#932](https://github.com/www-zaq-ai/zaq/issues/932)) ([867799e](https://github.com/www-zaq-ai/zaq/commit/867799eb58b20174320ed8f2d7256649ea8c069c))
* **prompts:** track defaults and restore customized templates [zaq-o8o] ([049efee](https://github.com/www-zaq-ai/zaq/commit/049efee8c5b441f83b9e8eeaecd239d394f3f3dc))
* **system-config:** add dedicated AI model settings and per-agent sampling ([#903](https://github.com/www-zaq-ai/zaq/issues/903)) ([850d4ea](https://github.com/www-zaq-ai/zaq/commit/850d4ea302dfeb62ce081e1a45a8365e175882e5))
* **traces:** show nested Action invocations in agent and workflow traces ([#924](https://github.com/www-zaq-ai/zaq/issues/924)) ([6b24c30](https://github.com/www-zaq-ai/zaq/commit/6b24c30b7b6df98683a0e28b7bc89d7cc11b9934))
* **workflows:** add sandboxed Lua evaluation action ([#910](https://github.com/www-zaq-ai/zaq/issues/910)) ([2693a8a](https://github.com/www-zaq-ai/zaq/commit/2693a8afaefc5c411a2fb95503a4e8133e00d6f5))


### Bug Fixes

* **agent:** authorize private request inspection and controls ([cf76676](https://github.com/www-zaq-ai/zaq/commit/cf76676aea707aaeb57b7fe9270c3aba820dd298))
* **agent:** clarify input-only history headers (zaq-qc6) ([18be31b](https://github.com/www-zaq-ai/zaq/commit/18be31bcb109d6f3951781393f906b44169c820f))
* **agent:** correlate Jido requests and fence runtime lifecycle updates ([ee66d5b](https://github.com/www-zaq-ai/zaq/commit/ee66d5b6be2d2d97bc04f0ed4fcf111410de0e21))
* **agent:** handle missing executor runtime references (zaq-emb.23) ([4ebee27](https://github.com/www-zaq-ai/zaq/commit/4ebee276c6342c9e1b364f49abac1f7af2aa7261))
* **agent:** preserve complete steering context with live targeting ([c4fae32](https://github.com/www-zaq-ai/zaq/commit/c4fae32236ecdbda70f8513372b9e92dbc2d5238))
* **agent:** preserve message authors and source timestamps ([ebf82e6](https://github.com/www-zaq-ai/zaq/commit/ebf82e6c8935c5c0d44eabf2c9e919d9ab4c8c13))
* **agent:** retain steering through tool and model-wait phases ([b0c5a27](https://github.com/www-zaq-ai/zaq/commit/b0c5a275f5bf5501062265f744062b3ca46335c1))
* **agent:** separate input attribution and preserve context order ([ecd8514](https://github.com/www-zaq-ai/zaq/commit/ecd85140567fa4b630d47caac3143de796c48193))
* **agent:** support metadata-driven reranking and safe diagnostics ([#927](https://github.com/www-zaq-ai/zaq/issues/927)) ([5fe3e4c](https://github.com/www-zaq-ai/zaq/commit/5fe3e4c6560c7fc1e60a25bac4498e3c7e1620bb))
* **agent:** terminate orphaned history lease executors [zaq-c4t] ([#930](https://github.com/www-zaq-ai/zaq/issues/930)) ([1f63f91](https://github.com/www-zaq-ai/zaq/commit/1f63f912e02197cb561776803fa42f8b7dc42880))
* **bo:** preserve persisted-answer evidence in presentation [zaq-cbc.15] ([32450bb](https://github.com/www-zaq-ai/zaq/commit/32450bb7da6665aeb49381aed4ae7ac6da43b294))
* **bo:** reconcile assistant rows by canonical message identity [zaq-cbc.9] ([967152f](https://github.com/www-zaq-ai/zaq/commit/967152f957d785bbc74b59f80f4f4c2c28cb8def))
* **channels:** cancel queued webhooks for inactive connectors (zaq-emb.25) ([5edc865](https://github.com/www-zaq-ai/zaq/commit/5edc8653231aca52cb4def9e73c0fd73cd144aac))
* **channels:** inherit transcript permissions for shared attachments ([773b14a](https://github.com/www-zaq-ai/zaq/commit/773b14aeaefca749d605fcf96d672fe7559c7d52))
* **channels:** preserve scoped SMTP merge resolutions during rebase ([0db54a2](https://github.com/www-zaq-ai/zaq/commit/0db54a2379ddd3f7b5abcdc1223ec4498c7239a7))
* **channels:** preserve widget failures before streaming ([e6fa224](https://github.com/www-zaq-ai/zaq/commit/e6fa224294e7c599cbf23c35049b6d61785d54db))
* **channels:** preserve widget measurements and refresh ingress status ([c77c5da](https://github.com/www-zaq-ai/zaq/commit/c77c5da9988b4507f92943ae9f36a5a0567bb0c2))
* **channels:** reject ambiguous provider capability lookups (zaq-emb.24) ([58ae048](https://github.com/www-zaq-ai/zaq/commit/58ae048f9ae4d0f94a390b2b15eb77b4ee2c384b))
* **channels:** resolve PR 835 history and connector boundaries ([5c1bac6](https://github.com/www-zaq-ai/zaq/commit/5c1bac6f75b759401a66a1ce466314513a83c1f4))
* **channels:** restore unscoped email delivery (zaq-emb.21.1) ([2e21ed6](https://github.com/www-zaq-ai/zaq/commit/2e21ed6e80d0c3ffa46f6972f70935635250b803))
* **channels:** retain canonical assistant correlation on status upserts [zaq-cbc.7] ([d52f37e](https://github.com/www-zaq-ai/zaq/commit/d52f37e3e3e89985f3bab2333b707eba68bd34b2))
* **channels:** skip SMTP listener startup ([#892](https://github.com/www-zaq-ai/zaq/issues/892)) ([b486eab](https://github.com/www-zaq-ai/zaq/commit/b486eab11bf06aa25e592f5c73a6ba3b3ecb813f))
* **channels:** supply widget topology during release startup ([d5521e9](https://github.com/www-zaq-ai/zaq/commit/d5521e964075355a07b1e7f6ed063a4eab1a9119))
* **channels:** unwrap widget history timestamps (zaq-ux1) ([32de562](https://github.com/www-zaq-ai/zaq/commit/32de562cf725c5009d99e1a0e87a216d3315381c))
* **channels:** use canonical assistant identity in web envelopes [zaq-cbc.8] ([0b87a12](https://github.com/www-zaq-ai/zaq/commit/0b87a1209d0087d0392ba7ca12279f8bf2023618))
* compare update badge against scheduling pod version ([bb574d6](https://github.com/www-zaq-ai/zaq/commit/bb574d68ada38bcf2b3e68d7b286c32897a176b3))
* **connect:** harden device sign-in lifecycle and polling [zaq-p8t.9] [zaq-p8t.10] [zaq-p8t.11] ([72fb989](https://github.com/www-zaq-ai/zaq/commit/72fb98945ec96cb638e57b8bc0487f4cb5cb27a3))
* **database:** allow owner-managed logins and schema grants ([#937](https://github.com/www-zaq-ai/zaq/issues/937)) ([a3f7c05](https://github.com/www-zaq-ai/zaq/commit/a3f7c05d1753cb5b038c0e98415e1445dcddc9da))
* **dev:** preserve WebBridge database override merge resolution ([622dc2b](https://github.com/www-zaq-ai/zaq/commit/622dc2b64e8e4bc0ee50c4853d22d4cd93737ac3))
* **e2e:** stabilize system config test and APT setup ([#939](https://github.com/www-zaq-ai/zaq/issues/939)) ([88c7e6e](https://github.com/www-zaq-ai/zaq/commit/88c7e6e4132ccfa9dbb1a77264166610818e01e3))
* **engine:** bind channel Person to resolved author (zaq-emb.2) ([8fef2b9](https://github.com/www-zaq-ai/zaq/commit/8fef2b9e316462ede5e337b0613f4f618996bce0))
* **engine:** distinguish reserved identity from stored history evidence [zaq-cbc.10] ([c668918](https://github.com/www-zaq-ai/zaq/commit/c668918c823a4baece1ee00e6db1e19c78861596))
* **engine:** fail closed on ambiguous data-source watch lookup (zaq-emb.21) ([c10359a](https://github.com/www-zaq-ai/zaq/commit/c10359a29cf229997e6f4f6befb1a90668d87ef6))
* **engine:** model Direct history with participant grants (zaq-emb.3.1) ([135b248](https://github.com/www-zaq-ai/zaq/commit/135b248ad723e7eb1bd09c13203a80bee69a1d56))
* **engine:** require Person ownership for private transcripts (zaq-emb.3.1) ([3ea9289](https://github.com/www-zaq-ai/zaq/commit/3ea9289ab39f013e8c56b5cfc40accb4e9a783d7))
* **engine:** support Zoi actions in scheduling ([#879](https://github.com/www-zaq-ai/zaq/issues/879)) ([ef796b9](https://github.com/www-zaq-ai/zaq/commit/ef796b900c589e67cc9c84eed7ea08e0d9d344d6))
* **history:** bootstrap verified Shared sender access (zaq-emb.27.29) ([7e35dc7](https://github.com/www-zaq-ai/zaq/commit/7e35dc7ffd7f8eb8845ba0ed914b84e1eac11f68))
* **history:** fence private execution races on real transactions ([7f77467](https://github.com/www-zaq-ai/zaq/commit/7f7746780706c6b39bedc2d20cab7b54b68d82aa))
* **history:** freeze execution receipt identity and terminal states ([d0dd9c5](https://github.com/www-zaq-ai/zaq/commit/d0dd9c52e4e9b7b2eb548696ae351e3786f335ca))
* **history:** handle conversation-less reuse and missing thread roots ([5e12253](https://github.com/www-zaq-ai/zaq/commit/5e12253c899a4f7d8b2646c0e0d047d86820a449))
* **history:** hydrate persisted attachments with fresh materialization handles ([66bc810](https://github.com/www-zaq-ai/zaq/commit/66bc8105c0b0432148cae64f6ab6729f508aa389))
* **history:** inspect persisted private answer telemetry (zaq-emb.28.2) ([7db1cca](https://github.com/www-zaq-ai/zaq/commit/7db1cca4b449f36ac85f10bccc03204e9701ee62))
* **history:** isolate failed receipt persistence before injection ([1611564](https://github.com/www-zaq-ai/zaq/commit/1611564bd4d3703a1117dd6d92e35bdecc6298be))
* **history:** persist rejected runtime input receipts ([9b80ddc](https://github.com/www-zaq-ai/zaq/commit/9b80ddc56d499dc7e5b9647c0d9af1402b777ccb))
* **history:** preserve credential and legacy execution bindings ([f1676f9](https://github.com/www-zaq-ai/zaq/commit/f1676f997dd0391417dfa55a68f5c5b57ca3c3cb))
* **history:** reject public finalization from steering receipts ([072d5b2](https://github.com/www-zaq-ai/zaq/commit/072d5b245db2ecdbbfefe606475c3a79393175db))
* **history:** retain exact membership evidence scope (zaq-emb.27.29) ([96bec2f](https://github.com/www-zaq-ai/zaq/commit/96bec2fe538432b40ee56859f3972f2cdfa1a96e))
* **history:** retain private runtime measurements and tool-only turns (zaq-emb.28.1) ([914ab2a](https://github.com/www-zaq-ai/zaq/commit/914ab2a394d30c94647f9753e8beacb8fd5a1bc9))
* **history:** retain terminal input rejection dispositions ([def30f9](https://github.com/www-zaq-ai/zaq/commit/def30f93948cdba6e0691afb97341b709e5acec3))
* **history:** retain tool evidence across native event replay (zaq-emb.28.3) ([f0f5bb2](https://github.com/www-zaq-ai/zaq/commit/f0f5bb20266f6fb6cbcaf39885b5b751edad1e07))
* **history:** scope DM threads to child transcripts ([a09c291](https://github.com/www-zaq-ai/zaq/commit/a09c291e42a225b4994ade2aad1af66cb83f968d))
* **history:** scope recipient execution admission by Person (zaq-emb.31.4) ([f60bc60](https://github.com/www-zaq-ai/zaq/commit/f60bc60a069657be91338297350df3b1674e1336))
* **ingestion:** import public permissions as Everyone grants ([9d6c297](https://github.com/www-zaq-ai/zaq/commit/9d6c297edc55db36bea96d8088a17e5357af09f1))
* **ingestion:** restore preparation progress and prevent stuck jobs ([#900](https://github.com/www-zaq-ai/zaq/issues/900)) ([a38bdeb](https://github.com/www-zaq-ai/zaq/commit/a38bdeb97ed91922d17d7c44585969e9861f3efd))
* **people:** enforce connector-scoped links and routing ownership ([6816de6](https://github.com/www-zaq-ai/zaq/commit/6816de620317eec70b245a173b0bd655a80126ec))
* **people:** reject legacy identity claims after connector archive (zaq-emb.2) ([23e5bde](https://github.com/www-zaq-ai/zaq/commit/23e5bdee7473bf40a64e374326d90e6b7dff34b9))
* **permissions:** expose document grant source on history foundation (zaq-emb.1) ([b1288c2](https://github.com/www-zaq-ai/zaq/commit/b1288c27bbcd8fa5567a6a5e1d37cbb53d3d44ea))
* **workflows:** handle registry loss at shutdown ([#880](https://github.com/www-zaq-ai/zaq/issues/880)) ([7acdadc](https://github.com/www-zaq-ai/zaq/commit/7acdadc6d72c637406ca8e651c1a434bcb92c371))


### Performance Improvements

* **channels:** reduce message processing query amplification ([7b99a2d](https://github.com/www-zaq-ai/zaq/commit/7b99a2d39ddaf95f801e3d8814f7a850a8401ce4))


### Refactoring

* **agent:** remove built-in Default Agent and legacy Pipeline ([#913](https://github.com/www-zaq-ai/zaq/issues/913)) ([acf2aff](https://github.com/www-zaq-ai/zaq/commit/acf2aff2368714566d9a4e6e760fff7f960ac881))
* **agent:** share the authorized request control boundary ([2b5c76d](https://github.com/www-zaq-ai/zaq/commit/2b5c76dc21d05d3d7f5f9e03f089d685227ec1fb))
* **bo:** retire legacy WebBridge transport (zaq-pkd.8) ([f088727](https://github.com/www-zaq-ai/zaq/commit/f0887271204633af143cd206381e6b6a5f2c6b43))
* **bo:** route chat through WebBridge (zaq-pkd.5) ([d8110e1](https://github.com/www-zaq-ai/zaq/commit/d8110e1ba4bacbca3042881fc077d68478537095))
* **bo:** use WebBridge conversation commands (zaq-pkd.6) ([795a77b](https://github.com/www-zaq-ai/zaq/commit/795a77b1eb57c760a7b36d86f02e1bfc4ccae775))
* **channels:** align widget adapter and connector controls (zaq-pkd.16.7) ([f413d12](https://github.com/www-zaq-ai/zaq/commit/f413d12467137d6a9070665f3a8e39adffc0f560))
* **channels:** centralize jido_chat adapter credential options ([#886](https://github.com/www-zaq-ai/zaq/issues/886)) ([6fea4ff](https://github.com/www-zaq-ai/zaq/commit/6fea4ffd76198fdd649415a288e30fb1ea3198c0))
* **channels:** centralize widget routing and provider labels ([1da37a2](https://github.com/www-zaq-ai/zaq/commit/1da37a2fb2739aa67769ff1e891b55832c85cdda))
* **channels:** separate widget submissions from assistant streams (zaq-pkd.20) ([b4d9dc7](https://github.com/www-zaq-ai/zaq/commit/b4d9dc713f4f632dec297859cc1d633550fed039))
* code standards enforcements and documentations ([f86fda4](https://github.com/www-zaq-ai/zaq/commit/f86fda4381e833eda775d5044119c2b1a828f105))
* **connect:** delegate OAuth rules and simplify credential gateway [zaq-p8t.6] [zaq-p8t.7] ([2069df3](https://github.com/www-zaq-ai/zaq/commit/2069df30e62210c12e3a12e381fc5b74b61d24f6))
* **contracts:** remove unused identity protocol proposals [zaq-cbc.12] ([e0792d5](https://github.com/www-zaq-ai/zaq/commit/e0792d5f432bf0e4a9b0a8781e05d405ff03246e))
* **engine:** consolidate private-channel conversation lifecycle (zaq-pkd.21) ([00ee6c3](https://github.com/www-zaq-ai/zaq/commit/00ee6c36bd16fb099dbd0b24078de32f21ffa886))
* **history:** consolidate execution verification and clarify lifecycle gates ([fdcb1f9](https://github.com/www-zaq-ai/zaq/commit/fdcb1f99a3b823097678376850e62016315b7e54))
* **history:** remove superseded plumbing and consolidate migrations ([a99b943](https://github.com/www-zaq-ai/zaq/commit/a99b943196b816ef8fc747cc7ede7480884fd3cc))
* keep history ownership access behind conversations context ([d6e5ef8](https://github.com/www-zaq-ai/zaq/commit/d6e5ef88bf93e49e51ed245e1f883dab877cc10d))

## [0.18.0](https://github.com/www-zaq-ai/zaq/compare/v0.17.0...v0.18.0) (2026-09-30)


### Features

* **agent:** pass enriched retrieval context (zaq-fuu.2) ([a6677f4](https://github.com/www-zaq-ai/zaq/commit/a6677f4a68fea061c2d80009043427c136afa6b4))
* **auth:** uplift OAuth callback result page ([b814418](https://github.com/www-zaq-ai/zaq/commit/b814418797e6a1a152b791830775e84b359ef129))
* **channels:** add actionable credential recovery links ([49876ee](https://github.com/www-zaq-ai/zaq/commit/49876ee23729037c71eae44abb6b3582160e2e10))
* **credentials:** groundwork to enable people's personal grants ([a3a6492](https://github.com/www-zaq-ai/zaq/commit/a3a6492f37e30de14a620c36820480ff3089c537))
* **credentials:** invalidate agent runtimes on auth changes ([59cb0d4](https://github.com/www-zaq-ai/zaq/commit/59cb0d4946fc45298cfc6215d90c51c7d6c881d2))
* **credentials:** migrate AI providers to Connect grants ([37f548f](https://github.com/www-zaq-ai/zaq/commit/37f548fd8f39910b5d17cbaf6030c26512593dca))
* **credentials:** migrate AI providers to Connect grants ([1e83086](https://github.com/www-zaq-ai/zaq/commit/1e830863b17dcd0e858cff61f2bba16952f3590f))
* **credentials:** UI to administer personal policy and provide personal grants ([e275b68](https://github.com/www-zaq-ai/zaq/commit/e275b6806fb82918d90b92de1fe3a0ccaeec37a8))
* **data source:** add permission update action (zaq-mc1) ([31d69c1](https://github.com/www-zaq-ai/zaq/commit/31d69c11dcd960fe8b0d33b239447671c91cb58d))
* **dba:** add container provisioning with safe restarts (zaq-f6s) ([d702999](https://github.com/www-zaq-ai/zaq/commit/d70299993ccb1eb3db2960d85094303d6213d4a4))
* **dba:** automate developer extension setup (zaq-f6s.9) ([116a003](https://github.com/www-zaq-ai/zaq/commit/116a0035b4df3d249ea54ec1e8d59008f913aa93))
* **dba:** bootstrap databases and restricted credentials (zaq-1yh) ([6dd4d9c](https://github.com/www-zaq-ai/zaq/commit/6dd4d9cc95cb32511e2d29936cb68d0beccdf532))
* **ingestion:** add multilingual indexing and search visibility (zaq-60a) ([2a2181d](https://github.com/www-zaq-ai/zaq/commit/2a2181d27bf7b2d1afb98a16477500d15fd6f8b6))
* **people:** add filter-scoped cross-page selection (zaq-iz2) ([aeea987](https://github.com/www-zaq-ai/zaq/commit/aeea987bc759164000c2c9650fbcf72dda4be593))
* **people:** add OTP authentication backend and revocable sessions ([8648b9d](https://github.com/www-zaq-ai/zaq/commit/8648b9d4683cdd802b941d74f0a2fa396e4eb320))
* **people:** add OTP authentication backend and revocable sessions ([f187d99](https://github.com/www-zaq-ai/zaq/commit/f187d99f5ed7241ddf7a46229da012395a7494a3))
* **people:** add OTP authentication backend and revocable sessions ([d7f4688](https://github.com/www-zaq-ai/zaq/commit/d7f46889886ceae8cb8cbc3371fea1518d4b5b1b))
* **people:** administer people sessions via BO ([d84c917](https://github.com/www-zaq-ai/zaq/commit/d84c917c4828811c6a88e27054cf00fcd1e15404))
* **People:** Authentication flow with UI ([db15209](https://github.com/www-zaq-ai/zaq/commit/db152098356ebff535095a76e2d99fead25a3de2))
* **People:** Authentication flow with UI ([f623991](https://github.com/www-zaq-ai/zaq/commit/f62399132cf76e95d546429a9dfb4d22f75aa933))
* **people:** bo access security settings ([4ee52be](https://github.com/www-zaq-ai/zaq/commit/4ee52be0f4ecba85be74dd4028bba74394c84276))
* **People:** Conversations list and details with sharing ability for people with permissions ([e7ebb7c](https://github.com/www-zaq-ai/zaq/commit/e7ebb7cd970b0c882ecba794486cca6726295dee))
* **people:** enable dedicate people permission layer ([ff07444](https://github.com/www-zaq-ai/zaq/commit/ff07444ed35bd10223ebfcdf22006767f6dca53a))
* **people:** enable dedicate people permission layer ([ab3e5f3](https://github.com/www-zaq-ai/zaq/commit/ab3e5f3755869da90e3e09e2dac533b91a75a6dc))
* **people:** enable dedicate people permission layer ([6114b2e](https://github.com/www-zaq-ai/zaq/commit/6114b2e09598f64b65a0243e5ab58815b5bec948))
* **people:** enhance people self service pages UX and UI ([845ed3c](https://github.com/www-zaq-ai/zaq/commit/845ed3c6df85c456950ea7975bbf0e9c26608b63))
* **People:** People profile page with edit controls ([f23f69d](https://github.com/www-zaq-ai/zaq/commit/f23f69d57572f2360569c9c335c0d79a6cf89c19))
* **people:** preserve destinations through login (zaq-ba7) ([e8b02e7](https://github.com/www-zaq-ai/zaq/commit/e8b02e75fa086934a9bd1d52e30c544942ce2841))
* **people:** redesign profile and add atomic channel ordering ([25415b5](https://github.com/www-zaq-ai/zaq/commit/25415b566626f6b7bd3971283bff516b3678fb82))
* **retrieval:** enrich chunk context (zaq-fuu.1) ([cf0932a](https://github.com/www-zaq-ai/zaq/commit/cf0932a73e0f73210f5b143abdea10d24054eeb6))
* **telemetry:** add agent LLM usage granularity (zaq-uy9.3) ([a660185](https://github.com/www-zaq-ai/zaq/commit/a660185aca2d3295f61771e8c0ab269f5a588a15))
* **web-browsing:** configure domain policy and store screenshots ([34d0b04](https://github.com/www-zaq-ai/zaq/commit/34d0b04509228b468c709fdf0b6f79b2d34f76e7))


### Bug Fixes

* **agent:** lifecycle unified identity ([2f9f2a7](https://github.com/www-zaq-ai/zaq/commit/2f9f2a7f9866a5ac5cb92102da63d4104be68832))
* **agent:** preserve runtime credential dispatch seam (zaq-jrg.54) ([9522e21](https://github.com/www-zaq-ai/zaq/commit/9522e21ae07edd8b50677141020bd71de79b5955))
* **agent:** reject invalid lifecycle actor fallback (zaq-yws) ([ffb3ed7](https://github.com/www-zaq-ai/zaq/commit/ffb3ed761889dbab5929b3580efe03ffd9b7a16f))
* **agent:** reject lossy skill body whitespace (zaq-gsq) ([a846262](https://github.com/www-zaq-ai/zaq/commit/a8462624febef7ac8baf1138314d5167800a2bac))
* **agents:** support for custom AI provider in configured agents ([86fc397](https://github.com/www-zaq-ai/zaq/commit/86fc39707c200b190458a4d928580615dde9acdf))
* **agent:** update factory to honor tool timeout param per turn ([aec7412](https://github.com/www-zaq-ai/zaq/commit/aec741235120f9f91095c4dd8d474c76c80b1f81))
* **authorization:** resolve current people and reject stale team access ([e6ad2ca](https://github.com/www-zaq-ai/zaq/commit/e6ad2ca758e7b837cc49168e4b85cd3f60f9e9d7))
* **bo:** cache missing system timezone (zaq-k1y) ([0e706ff](https://github.com/www-zaq-ai/zaq/commit/0e706ff4e64ea6aad045920c8adf9a9fc9b2c988))
* **bo:** default input value assign to nil when omitted ([1cc3a73](https://github.com/www-zaq-ai/zaq/commit/1cc3a73515d6fc9701d27a76e590d78490ea76f0))
* **browser:** select native runtime and add launch diagnostics (zaq-5j6.9) ([47c2028](https://github.com/www-zaq-ai/zaq/commit/47c20287333bdda92f2777985a575eadb1174267))
* **card:** assign unique dom id to component ([9128a5e](https://github.com/www-zaq-ai/zaq/commit/9128a5efef21a721e99bf5ed331344d64f7d47bf))
* **channels:** fetch Mattermost bot identity from token (zaq-s2e) ([e495d2e](https://github.com/www-zaq-ai/zaq/commit/e495d2e8c07b11536c65febab85543dba9c762b3))
* **channels:** route People portal URL lookup through Engine (zaq-jrg.53) ([c60eada](https://github.com/www-zaq-ai/zaq/commit/c60eadaeb280dbf959c6c5cd4fd29eff6f690e74))
* **channels:** route thread replies by root author (zaq-s14) ([a508f64](https://github.com/www-zaq-ai/zaq/commit/a508f6463444b4475e607eaba250c4f9eef5708e))
* **ci:** propagate fork coverage failures ([f917463](https://github.com/www-zaq-ai/zaq/commit/f917463b0197240661c97b2a79287c0edfc85e25))
* **ci:** rebuild LiveView to enforce session log filtering ([a0ca270](https://github.com/www-zaq-ai/zaq/commit/a0ca270562a89dd7ec3263603f1d59beb1011c89))
* **credential:** safely surface refresh token errors, tighten concurrent tests ([ac92e52](https://github.com/www-zaq-ai/zaq/commit/ac92e5240bc1f92b5d9e74107104338788ef4eab))
* **credentials:** collect composite data-source scopes (zaq-hil) ([30f9588](https://github.com/www-zaq-ai/zaq/commit/30f958882726ff5b4d23a821bbaf2dff170b35d5))
* **credentials:** harden provider resolution (zaq-vuo.5) ([b7fc850](https://github.com/www-zaq-ai/zaq/commit/b7fc85040fb1b7affc7f1a5cc0aa2fb948eb0b4c))
* **credentials:** migrate keyless AI auth to canonical no-auth (zaq-gmx) ([2f9f8d6](https://github.com/www-zaq-ai/zaq/commit/2f9f8d69b1e51dba417dcb42026a4c67b317b383))
* **credentials:** migration and refresh fixes ([cb01ff6](https://github.com/www-zaq-ai/zaq/commit/cb01ff65d8800bfb14d00c9fc2ea07e5f2202ea9))
* **credentials:** route global consumers through Engine (zaq-jrg.52) ([294f1b9](https://github.com/www-zaq-ai/zaq/commit/294f1b9ec5d1c8431019d74675ac21ccc236a1f4))
* **credentials:** route runtime resolution through Engine (zaq-jrg.51) ([f315f6b](https://github.com/www-zaq-ai/zaq/commit/f315f6b299c38df813fd26c7e8b3f59fa5d71d4b))
* **dba:** support bundled Compose setup and legacy adoption ([76a9029](https://github.com/www-zaq-ai/zaq/commit/76a902976a13dd26d3da868712aad061fdfdcc97))
* **e2e:** clean up Connect credentials during E2E reset ([74d537d](https://github.com/www-zaq-ai/zaq/commit/74d537d1b349815d25e0c86ff59f544c291a2de3))
* **e2e:** remove duplicate test blocks ([c07186e](https://github.com/www-zaq-ai/zaq/commit/c07186e34821782e65f7ba2106770700ae784d92))
* **identity:** normalize channel identities and enforce uniqueness ([0dcb03b](https://github.com/www-zaq-ai/zaq/commit/0dcb03bb1b49038568c57e2f2f26c7404234417d))
* **ingestion:** align multilingual search and CI fixtures (zaq-60a) ([a78ccd1](https://github.com/www-zaq-ai/zaq/commit/a78ccd14d16d0da7f58f1c15a961d1aa746a9cab))
* **ingestion:** derive staged extensions from downloaded artifacts ([931a492](https://github.com/www-zaq-ai/zaq/commit/931a4925a2a01cd43cca8e253469b45c7cf1aa71))
* **ingestion:** preserve downloaded file extensions for unknown MIME types ([8eeb038](https://github.com/www-zaq-ai/zaq/commit/8eeb038249f76f633ab65bfe7e85b70bd443b2cc))
* **ingestion:** restrict artifact extensions to registered mime types ([3c906a8](https://github.com/www-zaq-ai/zaq/commit/3c906a8cf4e0e7c00a35916a6866058968e997b7))
* **ingestion:** use cosine and lexical hybrid queries (zaq-4mu) ([daadbac](https://github.com/www-zaq-ai/zaq/commit/daadbacd4bbb4c989f054848712d488265424f01))
* **merge:** consolidate people atomically and preserve identity history ([f96b811](https://github.com/www-zaq-ai/zaq/commit/f96b8114befb7b26ea7cbbd83ac46d3c9478322e))
* **migration:** normalize legacy identities with rollback and replay coverage ([66d0aa6](https://github.com/www-zaq-ai/zaq/commit/66d0aa610b2ed365850e6334019e84bc0324d793))
* **people:** correct shared layout and auth hook expectations ([9c17b64](https://github.com/www-zaq-ai/zaq/commit/9c17b64a3c5275659a127b36a8d56eb1023833a3))
* **people:** isolate feature hook registration (zaq-msu) ([ca80e0a](https://github.com/www-zaq-ai/zaq/commit/ca80e0ac815736d1e0b7630658268f5d32a71156))
* **people:** remove all people use Everyone instead, apply badge for people's status field ([f460855](https://github.com/www-zaq-ai/zaq/commit/f460855b3f0d890550ce004d6195de68506857dc))
* **people:** unify settings menu entries ([e30b5db](https://github.com/www-zaq-ai/zaq/commit/e30b5dbcfae9b6cea6333911486b7ee622548668))
* **Rate Limit:** adhere to new pubsub metadata shape ([6f1c9f6](https://github.com/www-zaq-ai/zaq/commit/6f1c9f6aaa3e7624e4f809fed875fc6e8bd17140))
* **retrieval:** default cosine cutoff to 0.45 (zaq-nar) ([b4ce683](https://github.com/www-zaq-ai/zaq/commit/b4ce683f03820b04ff7d6d76f2c64db356e4814a))
* **retrieval:** fuse direct matches per chunk (zaq-aj2) ([8590df8](https://github.com/www-zaq-ai/zaq/commit/8590df859e8eba1c14a2939497272768e6be7427))
* **retrieval:** use LLM-authored lexical terms throughout search (zaq-f87) ([ccb41ba](https://github.com/www-zaq-ai/zaq/commit/ccb41ba797cc03ff1010071200a22320a1758d66))
* **Slack:** icon dimension ([ee18585](https://github.com/www-zaq-ai/zaq/commit/ee18585a862f6b9aa3d80012b3fb264ce69b0f71))
* **smtp:** route BO test emails through channel delivery ([724f0ee](https://github.com/www-zaq-ai/zaq/commit/724f0eeab4806ba8a4f58a681388cd2a88979a47))
* **storage:** resolve decomposed Unicode paths (zaq-lcj) ([7e9ad87](https://github.com/www-zaq-ai/zaq/commit/7e9ad872153522590d158949b05aa2f7d8f80759))
* **ui:** compact list selection controls (zaq-4v4) ([eeae929](https://github.com/www-zaq-ai/zaq/commit/eeae929e25277ced7463a2a2232e5b3aa6ee4ccd))
* **UI:** regression on input ([f1d3c6e](https://github.com/www-zaq-ai/zaq/commit/f1d3c6e5c667b394aa9f10f08d24a98aac4e2189))
* **ui:** self-host design system fonts ([8b3a4d9](https://github.com/www-zaq-ai/zaq/commit/8b3a4d98b4d0d44da57542fd169d5b9b60d0723e))
* **web-browsing:** avoid retrying screenshot folder creation ([96ac48e](https://github.com/www-zaq-ai/zaq/commit/96ac48e68c00628dfc50cca648b4ae038cada1b9))


### Refactoring

* **bo:** add CardShell and adopt on channels hub cards ([b76f617](https://github.com/www-zaq-ai/zaq/commit/b76f617e39b072a0320ff810da6c411ebeb3a2b0))
* **bo:** apply design system to login and password flows ([1c817e9](https://github.com/www-zaq-ai/zaq/commit/1c817e95980cf04ecceb262825e5839f1a8bd6b1))
* **bo:** migrate change password to design system ([dc783b0](https://github.com/www-zaq-ai/zaq/commit/dc783b022585781424b419a6a163bf2cbb39dbbc))
* **bo:** migrate channels hub UI and ghost back navigation ([81b0bed](https://github.com/www-zaq-ai/zaq/commit/81b0bed0583acb7a3dc392dfeca37d131fb7752f))
* **bo:** unify password policy UI and field hints on DS inputs ([ce555d7](https://github.com/www-zaq-ai/zaq/commit/ce555d73930d0e91b5fe4c8305cccec69badad78))
* **credentials:** contract-hardening for people's credentials ([d8562b2](https://github.com/www-zaq-ai/zaq/commit/d8562b25afeb8d94c72cde84f0694cf80b462cd7))
* **credentials:** credentials storage with mutations for atomic policy saves ([670e0a5](https://github.com/www-zaq-ai/zaq/commit/670e0a5c7a5f434013f412d0cb00a2316f2aff1f))
* **credentials:** update credential schema to support person owned grants ([563b1bb](https://github.com/www-zaq-ai/zaq/commit/563b1bbc51617504faa5907ffa9f5c017fdeb6bf))
* **migrations:** move dba with create extensions outside migrations to run with no superuser ([cd7016a](https://github.com/www-zaq-ai/zaq/commit/cd7016ad63bddc289b1d0f67e60e33119fe67c3f))
* **people:** align sign-in page with BO AuthLayout shell ([e2acd2d](https://github.com/www-zaq-ai/zaq/commit/e2acd2de09068a7a6066839ab987fa8fffc96c0d))
* **People:** Document merge locks and dedicate changeset for merge updates ([ffa0ba0](https://github.com/www-zaq-ai/zaq/commit/ffa0ba0e44bf9928c6fb4e40509246f5c84182a9))
* **people:** properly separate boundaries in code and tighten logout ([db5c0f8](https://github.com/www-zaq-ai/zaq/commit/db5c0f8b7763d8f31d659f2ab9a9ac8cec17fe2c))
* **people:** reuse shared card shell (zaq-xz1) ([70311b8](https://github.com/www-zaq-ai/zaq/commit/70311b881afbfe49df00f101dd48e720ac1b7a89))
* **retrieval:** remove redundant distance field (zaq-e56) ([757313f](https://github.com/www-zaq-ai/zaq/commit/757313fb2eb51137306fcbd106a222253ca0c114))

## [0.17.0](https://github.com/www-zaq-ai/zaq/compare/v0.16.0...v0.17.0) (2026-09-07)


### Features

* **Action:** Delete document action ([c3a4a71](https://github.com/www-zaq-ai/zaq/commit/c3a4a7172aa3a69a401e505217cae54335890da2))
* **action:** expose a workflow and agent action to update message routing rules ([53703ed](https://github.com/www-zaq-ai/zaq/commit/53703ed09dcc43bece9c0ffc31a52c482eafe9b4))
* **Actions:** add a new action to notify BO users ([1d6ed08](https://github.com/www-zaq-ai/zaq/commit/1d6ed088ddcdb62f4c161dc9459c71504aaeb8bf))
* **actions:** add a new action to query whitelisted resources with specific fields exposure for secure access ([e638435](https://github.com/www-zaq-ai/zaq/commit/e6384354f0f1859dd5c4939653b198c91a704a67))
* **actions:** add the channels config to the query resource tool ([64c34bd](https://github.com/www-zaq-ai/zaq/commit/64c34bd0cb7c35d8f997c32f9499accf496b6e72))
* **actions:** conver ensure_person schema to ZOI, expose it to the tools registry for agent/skills discovery ([2098dcf](https://github.com/www-zaq-ai/zaq/commit/2098dcff6b435b4091e8dea0b75d3f13dda5ebb2))
* **Action:** secure http request with configuration, define an http credential provider to leverage auth credentials for authenticated requests ([96a2c60](https://github.com/www-zaq-ai/zaq/commit/96a2c60c9f4a51c0901ebfb573291c27fe16f053))
* **actions:** update a person info and/or channels with merge ability ([3ce8592](https://github.com/www-zaq-ai/zaq/commit/3ce85922898d81c8dcf2437ee149287cb1313384))
* **Agent Skills:** migrate custom code to Jido.AI.Skill and support Skill resources ([ca7b695](https://github.com/www-zaq-ai/zaq/commit/ca7b6959a1634a21ec7837d828d49e5732666ddb))
* **Agent Skill:** support binary resources ([54523f8](https://github.com/www-zaq-ai/zaq/commit/54523f8522de0ce7ef223093442c2e3206abc38b))
* **agent:** add encode_base64 and decode_base64 tools ([2722408](https://github.com/www-zaq-ai/zaq/commit/2722408e2e16d67f126b55afe16650b8e4e578f3))
* **agent:** add encode_json and decode_json tools ([9524ae4](https://github.com/www-zaq-ai/zaq/commit/9524ae4f7b426a8a4f77e9cbd58b0d69f0caf139))
* **agent:** support base64 files and canonical folders ([75392d9](https://github.com/www-zaq-ai/zaq/commit/75392d9ec9f91bd75ca7f85c87bda95835cdcc43))
* **bo:** manage disk provider volumes ([237f76b](https://github.com/www-zaq-ai/zaq/commit/237f76b0200934ed42c16ac3e878710ae9707b84))
* **bo:** unify history feedback modal with chat ([b238dd7](https://github.com/www-zaq-ai/zaq/commit/b238dd76603d1edd65ccb34e7b9b7738abb9fcde))
* **channels:** add disk data-source bridge over ingestion volumes ([4f95fec](https://github.com/www-zaq-ai/zaq/commit/4f95fec4b7e7c24914f7951b186cef5c34c21605))
* **channels:** add http_request action and general.http_request tool ([fba4659](https://github.com/www-zaq-ai/zaq/commit/fba46593ced57b77feb5d515a78248cd391767bb))
* **channels:** scope disk bridge operations to channel configs ([94191b2](https://github.com/www-zaq-ai/zaq/commit/94191b2a36985b0850340989b4a41a82b5712324))
* **contracts:** add materializing_event to record, excluded from json ([1fa22d0](https://github.com/www-zaq-ai/zaq/commit/1fa22d0624ad8fe6a97036223ff3bf90236b7a99))
* **data source:** enforce external data sources with provider's permissions and person's identity ([f05a55b](https://github.com/www-zaq-ai/zaq/commit/f05a55b50b167345eb201519908fd96641d610c0))
* **imap:** support attachments in incoming emails ([029d59a](https://github.com/www-zaq-ai/zaq/commit/029d59a2c366507b3893d058d1e1c2645e4d1384))
* **ingestion:** browse and preview materialized provider records ([43adafe](https://github.com/www-zaq-ai/zaq/commit/43adafe2f1967bcc496cc0159a33a8375fe0d056))
* **live:** add skill resource uploads backed by ingestion volumes ([c11dd04](https://github.com/www-zaq-ai/zaq/commit/c11dd049c602d8213064ef29a971b0a8d82a83d8))
* **live:** cap skill resource uploads and inline the resources panel ([185047d](https://github.com/www-zaq-ai/zaq/commit/185047d7047e30bae7c148bb02ca51211d2fdf86))
* **media:** Receive media from channels and relay to agent with proper logs ([342d6eb](https://github.com/www-zaq-ai/zaq/commit/342d6eb125a192bf24205de02be56025838022fc))
* **message_routing:** enable person based message routing ([7a788c5](https://github.com/www-zaq-ai/zaq/commit/7a788c5005221ba3e85e2bbf900b652e6b7c615f))
* **storage:** persist disk volumes in channel configuration ([987e791](https://github.com/www-zaq-ai/zaq/commit/987e791b9cb9bcb3fc6fccdc4a180335c0818dfb))


### Bug Fixes

* **agent:** allow private skill resource loading ([68aad62](https://github.com/www-zaq-ai/zaq/commit/68aad620231ea2e1305ce4837a175fc92bde0b74))
* **agent:** enable LuaEval with Lua runtime dependency ([8c6f12d](https://github.com/www-zaq-ai/zaq/commit/8c6f12ddb70acb086806cb583e668e2a6cee9d9f))
* **Agent:** enforce model max context size per turn ([8c77be5](https://github.com/www-zaq-ai/zaq/commit/8c77be5232c0f0da6936d9d60a1a9f0b084838d9))
* **agent:** handle binary content in context estimation ([794bbb5](https://github.com/www-zaq-ai/zaq/commit/794bbb517c7f56c97f72cf804ef4139ac67d642e))
* **Agent:** pass max context cfg to legacy answering agent ([966db9b](https://github.com/www-zaq-ai/zaq/commit/966db9b819de54cd022cf33c62f44caf53539061))
* **agent:** prevent filesystem discovery for DB-backed skills ([6691e54](https://github.com/www-zaq-ai/zaq/commit/6691e54f02e055e8c81ecfd6113f4b50fd88139a))
* **agent:** resolve skill resources by exact name ([f1446a2](https://github.com/www-zaq-ai/zaq/commit/f1446a228e9a124d35489be0f784e23a620595d7))
* **bo:** show bulk action bar when raw is selected and adjust history test ([0cf1220](https://github.com/www-zaq-ai/zaq/commit/0cf1220c58ece7b770c2c4f5b44a899585a4ffe8))
* **bo:** stop saved feedback note overlapping action buttons ([1a90dfc](https://github.com/www-zaq-ai/zaq/commit/1a90dfce102ebacb7fb1bcfe9f116ebd9e512bc0))
* **channels:** support Mattermost skin-tone reactions ([982d68a](https://github.com/www-zaq-ai/zaq/commit/982d68a7eeb26c52163a1b8db80dc7fa04cc3d62))
* **channels:** use provider roots and canonical folder ids for browsing ([840f629](https://github.com/www-zaq-ai/zaq/commit/840f6291d0384677796bb77644a6f8a46a58a2c8))
* **Data source:** get document on google drive use valid field mask ([623088e](https://github.com/www-zaq-ai/zaq/commit/623088e516d459a37248f00238e0ba9e2151b776))
* **data source:** seal watched records to make them safe for materialization ([2405f45](https://github.com/www-zaq-ai/zaq/commit/2405f456fa0ff8af604a36b21e12a01479f37a2a))
* **e2e:** history detail page is now open on clicking the raw of the table and not the view link ([3a06c5d](https://github.com/www-zaq-ai/zaq/commit/3a06c5d7649f3ad22b0446bfc52f0937331bf5db))
* **e2e:** login initial browsing session per env. ([13c0ef1](https://github.com/www-zaq-ai/zaq/commit/13c0ef137864d75cda33985087964996e26f0eca))
* **e2e:** stabilize async ingestion waits without drawer auto-open ([7c1edac](https://github.com/www-zaq-ai/zaq/commit/7c1edacfdaff64e61d5c486bb72c1a37808f17ce))
* **e2e:** target drawer Cancel button in agents cancel test ([db9de74](https://github.com/www-zaq-ai/zaq/commit/db9de7462d4732efe1cce0c53499d36987841f34))
* **e2e:** test ingestionStarted no longer waits for "Monitor jobs (1 active)  it now checks: "Ingestion started." toast appears. ([ef23f70](https://github.com/www-zaq-ai/zaq/commit/ef23f70aadf0b328d557ffb6a7c0f50aadc269c2))
* **email:** include subjet into Message.Incoming content for agents and conversation history ([8e06ccb](https://github.com/www-zaq-ai/zaq/commit/8e06ccbcf85b67d80919746376f1b1a5ac54bd9a))
* **google drive:** connect the new file upload action ([ad34aec](https://github.com/www-zaq-ai/zaq/commit/ad34aec4c5e836da08bf50a7f4cbbe5625b7f719))
* **Ingestion UI:** wiring to data source gaps ([613cd3b](https://github.com/www-zaq-ai/zaq/commit/613cd3b2bb9241f6d670e8b94eeb4f0d79439073))
* **ingestion:** diagnose rejected watch records ([33a6562](https://github.com/www-zaq-ai/zaq/commit/33a65624de05e8a5639c1331080fc063e7a527cc))
* **ingestion:** empty state when no data source is enabled, keep ingestion async for now and remove related controls from ui ([6553d44](https://github.com/www-zaq-ai/zaq/commit/6553d44a802334d604e24eb66487dfdb86a3b2aa))
* **ingestion:** keep runtime dependencies out of persisted jobs ([dfddd6d](https://github.com/www-zaq-ai/zaq/commit/dfddd6d6e403c414c40c2103e0628501983e25d2))
* **ingestion:** preserve materialization actor context ([97d9f4f](https://github.com/www-zaq-ai/zaq/commit/97d9f4f56cce8dfb15d985b41a74dff095d11ed5))
* **ingestion:** refresh file browser after async ingest enqueue ([a17bdce](https://github.com/www-zaq-ai/zaq/commit/a17bdce6a5e68e80fd27ef225aaf194361037d8e))
* **ingestion:** show ingest success as overlay toast above jobs drawer ([6655000](https://github.com/www-zaq-ai/zaq/commit/66550000809c96cc9925608fdb04a4b93273d423))
* **skills:** resolve uploads from current resource locations ([f862f7d](https://github.com/www-zaq-ai/zaq/commit/f862f7d697d1136e1463f2058471eaa11a9adf10))
* **storage:** align storage with existing data source actions for search, list and create documents ([0516fd3](https://github.com/www-zaq-ai/zaq/commit/0516fd384578134cfb11a4874a145137f54711ff))
* **storage:** enforce permissions on edit, move and delete documents ([1f607a2](https://github.com/www-zaq-ai/zaq/commit/1f607a2774f0e59fdbed92588f8b250e9ca7a6a7))
* **storage:** honor search paths and verify disk agent flow ([268298e](https://github.com/www-zaq-ai/zaq/commit/268298ecc16440ed62c69492c9cf2224feccb69a))
* **storage:** propagate actors and enforce disk entry permissions ([dbeaf34](https://github.com/www-zaq-ai/zaq/commit/dbeaf34e4044cb392a58cd717baa2f08e4fe3120))
* **storage:** properly count entry principals ([c633b70](https://github.com/www-zaq-ai/zaq/commit/c633b70576b06ecc19afd529f1ce58d6e948d9c2))
* **storage:** reject sibling path-prefix escapes ([8d14a12](https://github.com/www-zaq-ai/zaq/commit/8d14a12658b092438801fa45da8dac9255c57a29))
* **test:** eliminate suite warnings ([4e40503](https://github.com/www-zaq-ai/zaq/commit/4e40503eb495fa2fee9c65a682c17ad9df0732bb))
* **test:** format wait_for_idle_server guard clause ([78580a2](https://github.com/www-zaq-ai/zaq/commit/78580a2f4f2f4c9a76936573c5c19b7b6ad2bf1b))
* **test:** isolate batch trigger concurrency spec from PubSub pollution ([cbe6f27](https://github.com/www-zaq-ai/zaq/commit/cbe6f276e8c5ab3a339e5b268a5161b7fb43a88e))
* **test:** stabilize agent delete and IMAP listener sink error tests ([fbea05c](https://github.com/www-zaq-ai/zaq/commit/fbea05c0a15c238d33112881cbab4fa97166270b))
* **ui:** compute flash clear JS after default id is assigned ([d5e2590](https://github.com/www-zaq-ai/zaq/commit/d5e25905fe70de9e953618a8b502aa4d327d2f0f))
* **ui:** stabilize select dropdown sizing and panel positioning ([b44e4f1](https://github.com/www-zaq-ai/zaq/commit/b44e4f1aa7f3213d0558235761df9be711dcf329))


### Performance Improvements

* **Data source:** Avoid N+1 queries on Record Authorization ([a741cd7](https://github.com/www-zaq-ai/zaq/commit/a741cd7a5bb76295f46e33cc0d63f9ada8e1c668))
* **e2e:** parallelize CI by browser and mint BO sessions directly ([55cf7f8](https://github.com/www-zaq-ai/zaq/commit/55cf7f88c7442140469b3988f8e11cf78f9c4c7c))
* **storage:** batch permissions and ancestors load to avoid N+1 queries ([ce231f8](https://github.com/www-zaq-ai/zaq/commit/ce231f888b33487a46e3b0b4ea945379d54028b6))


### Refactoring

* **Action:** shift update_document to record with `provenance_ref` ([ff5413f](https://github.com/www-zaq-ai/zaq/commit/ff5413fc994eb64999d92797aed3defb9b31ebf0))
* **actions:** integrate code review comments for securing resource query and batch action migration to zoi schema ([4ff7452](https://github.com/www-zaq-ai/zaq/commit/4ff7452894da9e6ebcb4f32829477974e7c82d10))
* **Actions:** introduce the materialization event to lazily download documents from Data sources ([b823d85](https://github.com/www-zaq-ai/zaq/commit/b823d8558e1b5c8267bb326abd0e561a6d7be568))
* **Actions:** Make sure to enforce permissions for notify user action reusing query resource permission check ([b4f930f](https://github.com/www-zaq-ai/zaq/commit/b4f930f5b643e4e630c25d73f06629605c5a494b))
* **actions:** refocus the encoding and decoding actions and remove additional unsollicited computations ([001c022](https://github.com/www-zaq-ai/zaq/commit/001c022b1b40016480883590daad3f18253e9769))
* **actions:** removed dead code and add tests to cover more cases in update person action ([ba10a39](https://github.com/www-zaq-ai/zaq/commit/ba10a39d08b851ad8123ef059691bc8d06817103))
* **agent:** convert base64 action schemas from nimble to zoi ([bf1c014](https://github.com/www-zaq-ai/zaq/commit/bf1c01419a5b9d1b839464e366a8e2575fd0a230))
* **agent:** convert http_request schema from nimble to zoi ([2d45f95](https://github.com/www-zaq-ai/zaq/commit/2d45f950740390774eefb77e5302e3f40ae94b07))
* **agent:** remove legacy skill prompts and inert limits ([3aada7c](https://github.com/www-zaq-ai/zaq/commit/3aada7c8ed4e66858d6461c8b808e8503ba18871))
* **Agents:** map Record data to ContentParts in after_tool_call callback for agent consumption, adapt server_ref for correct short handle retrieval ([1515727](https://github.com/www-zaq-ai/zaq/commit/1515727a738368770c7af1bd0bb4ddece188fb9b))
* **bo:** add Drawer component and migrate Agents create/edit to slide-over panel. ([056aa8c](https://github.com/www-zaq-ai/zaq/commit/056aa8cfc0f4c0741dff4dc54e1ed7542b304979))
* **bo:** add page breadcrumb DS component for workflow pages ([879fac8](https://github.com/www-zaq-ai/zaq/commit/879fac8d80b70e01211763ac233ffe9456f3f1b5))
* **bo:** add scroll_max presets and wrapper_class to Table ([b8ba66d](https://github.com/www-zaq-ai/zaq/commit/b8ba66db546b58c1cdcf80b7254f1775a30c62c2))
* **bo:** align history toolbar with ingestion and row-click navigation ([888a882](https://github.com/www-zaq-ai/zaq/commit/888a882f07a2a3c2798d514d6a75ec48c622cbbd))
* **bo:** default tables to non-scrollable page layout ([47244df](https://github.com/www-zaq-ai/zaq/commit/47244dff221826e7c5d4962017b9849a8889c397))
* **bo:** extract DesignSystem.Switch for form boolean toggles ([3bb2c8d](https://github.com/www-zaq-ai/zaq/commit/3bb2c8dc2196c2411b4803abec6fd5b7cd8fcdd3))
* **BO:** leverage the new incoming message router when picking agent in the Chat page ([42db851](https://github.com/www-zaq-ai/zaq/commit/42db8515984fa1552ab5dc002e439370366c262c))
* **bo:** migrate feedback modal to DS and add secondary pill active ([c41029f](https://github.com/www-zaq-ai/zaq/commit/c41029fecbb70a119e571a28849264fb47c594d6))
* **bo:** migrate history status and channel filters to compact selects ([5ee8168](https://github.com/www-zaq-ai/zaq/commit/5ee8168d7a695d7a316fb9bd94e92b95279f707a))
* **bo:** migrate workflow detail and run detail page headers ([1188223](https://github.com/www-zaq-ai/zaq/commit/118822310afe6b3356eda3017a2373fe0c268d6d))
* **bo:** move ingestion jobs panel into a right drawer ([089f304](https://github.com/www-zaq-ai/zaq/commit/089f3043c443395b0f7113eb4e167d2bf5959d47))
* **bo:** move page titles and subtitles into BOLayout header ([3b39124](https://github.com/www-zaq-ai/zaq/commit/3b39124838365dfd5abdcba55c1ae0f7e5a360c6))
* **bo:** move Skills form to drawer and close on create ([a46ae6d](https://github.com/www-zaq-ai/zaq/commit/a46ae6dcfb4b8cfdcd3a84e0ccae8bc8c3e7d55e))
* **bo:** rename add-action buttons and align plus icon ([41d398d](https://github.com/www-zaq-ai/zaq/commit/41d398dabfb7dfde6d546f4855c924048681085e))
* **bo:** replace buttons in workflow detail page ([47d850b](https://github.com/www-zaq-ai/zaq/commit/47d850ba5496407a3615e85d7f70c7acd1f4aa02))
* **bo:** replace table to DS component ([21582f3](https://github.com/www-zaq-ai/zaq/commit/21582f3932b88d29e98545c476dce51a3287bb15))
* **bo:** replaced table of runs in workflow detail page to use DS ([17c96a2](https://github.com/www-zaq-ai/zaq/commit/17c96a2cc312e5f679b1e10472229f8db42b282a))
* **bo:** show action buttons on hover in the table of history page ([13d48f2](https://github.com/www-zaq-ai/zaq/commit/13d48f27f3c218a208b76c9bcd4570711aeb6557))
* **bo:** unify upload modals via ModalUpload for workflow import ([f2ebc3a](https://github.com/www-zaq-ai/zaq/commit/f2ebc3a8d73e708044459ca59bfb5a8e968ca0ac))
* **bo:** use component labels on history filters and improve select layout ([954c713](https://github.com/www-zaq-ai/zaq/commit/954c713ef5ec2854b0b89878f18104186f031780))
* **bo:** wire Agents drawer footer to DesignSystem.Button ([641a077](https://github.com/www-zaq-ai/zaq/commit/641a0777cb3fcdadaebeebe540f45d49e748c0e2))
* **bo:** wire Skills page buttons to DesignSystem.Button ([5ac2acb](https://github.com/www-zaq-ai/zaq/commit/5ac2acbcbeff22e672567855ab511de1d9e660e3))
* **channels:** move HttpRequest struct to top-level Zaq.HttpRequest ([7481e3a](https://github.com/www-zaq-ai/zaq/commit/7481e3aed10e89449b189df485b996d0b78a7d8c))
* **code:** code review comments integration ([9e5d39a](https://github.com/www-zaq-ai/zaq/commit/9e5d39af95390152e15800869b518774389ee983))
* **communication channels:** Centralize Incoming message routing rules inside engine, resolve person identity in engine ([e4c0c73](https://github.com/www-zaq-ai/zaq/commit/e4c0c7369baaec018b18fecd2c92c4b362088f71))
* **Communication:** setup new Record materialization handlers ([1515727](https://github.com/www-zaq-ai/zaq/commit/1515727a738368770c7af1bd0bb4ddece188fb9b))
* **data source:** hardening code standards for permission checks ([ec9811d](https://github.com/www-zaq-ai/zaq/commit/ec9811d16e715bd56a67baaa109521a3f93d8da1))
* **Data source:** introduce a provenance token to sign key record fields for sensitive actions ([bcaf2d3](https://github.com/www-zaq-ai/zaq/commit/bcaf2d3801d219a6b36b786bfd586aaf080b05a2))
* **Data source:** provenance token to provenance ref to avoid Jido.AI redaction. Remove parent_ids and updated_at fields from provenance signature. Include provenance_ref in opaque alias to avoid transcription errors ([1f558ce](https://github.com/www-zaq-ai/zaq/commit/1f558cec770e142008c6565fda4d591bb51544ac))
* **data source:** remove the materializer from data source tool ([8a36196](https://github.com/www-zaq-ai/zaq/commit/8a361969be848451f27e45b1af6367f8b04e86e4))
* **design:** migrate ingestion status timestamps to table_datetime ([ad02d2c](https://github.com/www-zaq-ai/zaq/commit/ad02d2c269a35288a23f7e14ec8e29589fb92636))
* **Disk:** migrate file operations into new disk data source ([97d34ea](https://github.com/www-zaq-ai/zaq/commit/97d34eae6a8ad27f2e7a888299720506e4c1c70f))
* **e2e:** use regular login flow for authentication ([ffb2e5c](https://github.com/www-zaq-ai/zaq/commit/ffb2e5c7c74a4b7c80eab48bba2c06d1cb93b211))
* **factory:** simplify callback implementation to avoid credo findings ([6adac1e](https://github.com/www-zaq-ai/zaq/commit/6adac1e0a960d6a2277c8fe5d28e5f5016f396c1))
* **http_request:** correct the node boundaries violation, remove test related backdoor in req options ([5b41f25](https://github.com/www-zaq-ai/zaq/commit/5b41f254fb5d43e4eaeced720072e01be519b08a))
* implement code changes based on PR review ([b2869af](https://github.com/www-zaq-ai/zaq/commit/b2869afab39f94d9e0a38a2e96a707fd1e361c79))
* implement code reviews findings ([385b200](https://github.com/www-zaq-ai/zaq/commit/385b2006047bd3cd2e71917369bb9eb769c892f1))
* **Ingestion:** finalize ingestion transition from hardcoded disk to data source driven display ([90c25df](https://github.com/www-zaq-ai/zaq/commit/90c25dffdca6db8e7fcbbe0e1374611ea5d238d1))
* **ingestion:** materialize disk records via signed handle ([d3c43df](https://github.com/www-zaq-ai/zaq/commit/d3c43df54996999baab789d20c62881acf1238b5))
* **ingestion:** name disk records by source, drop record shaping ([c2f8626](https://github.com/www-zaq-ai/zaq/commit/c2f8626bd8c1d23861d2329f0359bd821af0a1cb))
* **ingestion:** remove sidecar specific code with cleanup migration ([514f3bb](https://github.com/www-zaq-ai/zaq/commit/514f3bbd04eaef9a57806f3b7a1364e6580024ef))
* **ingestion:** rename materialize_record action to materialize_document ([96669a3](https://github.com/www-zaq-ai/zaq/commit/96669a38833c6fcd946a366dbf20fbe024f169b7))
* **ingestion:** type explorer entries, extract identity resolution ([5090945](https://github.com/www-zaq-ai/zaq/commit/50909457e3da37d5c7d8783b55eaef6dad413160))
* **ingestion:** update phoenix_live_view to fix test-harness, increase coverage on ingestion live page ([09b071c](https://github.com/www-zaq-ai/zaq/commit/09b071c0e297516fbdac0c0cdcc3b7b9468fd697))
* **message_routing:** add an upsert rules method in the context, add an action to invoke the new upsert rules ([c3f84b5](https://github.com/www-zaq-ai/zaq/commit/c3f84b58a5743f343b6398cca5500c5ca1fcb176))
* **message_routing:** implement approved code review changes ([ae599e6](https://github.com/www-zaq-ai/zaq/commit/ae599e6f355f3ebf1ee853b6b18eccadb0e071cc))
* **message_routing:** re-align message names with new engine message router ([0122831](https://github.com/www-zaq-ai/zaq/commit/01228314c40e7f173216e693dc9b1b7c30331269))
* **NodeRouter:** continue migrating code for removal of call/4 and call/5 ([a54e7c4](https://github.com/www-zaq-ai/zaq/commit/a54e7c47263bb5a3c326092dc7910d6d8c6afa9d))
* **permissions:** move public permissions into global resource permission module, remove document tags for public share ([425e57a](https://github.com/www-zaq-ai/zaq/commit/425e57a8c049b9fa9bf60fc179c5ab7061c972d3))
* **Record:** materialize records via handle, use new Jido.AI callbacks to let agent deal with short handles and avoid LLM transcription errors ([92cffd7](https://github.com/www-zaq-ai/zaq/commit/92cffd7de67683384e758ed2116f37dc1340512a))
* reduce duplicate codes flagged by ex_dna ([fc54e75](https://github.com/www-zaq-ai/zaq/commit/fc54e7526caea8a560e947a52098ac4db1f21676))
* remove deprecated compatibility APIs ([a57df5b](https://github.com/www-zaq-ai/zaq/commit/a57df5bbe8ebf2394f31e5262493ea2ed4ac8334))
* **skills:** access resources through the disk bridge ([4a0da38](https://github.com/www-zaq-ai/zaq/commit/4a0da3838f03d9d6f23d517c79ce9548e1feb985))
* **test:** isolate dependencies for branch testing ([7cb35b3](https://github.com/www-zaq-ai/zaq/commit/7cb35b3c2edc3296547fb45c6a94dd4bdd6a3642))
* **test:** share integration agent lifecycle setup ([08cebe3](https://github.com/www-zaq-ai/zaq/commit/08cebe39fa4407511b6c6f701c0ed82a996280b1))
* **web:** drop UploadFlash, report skill uploads via overlay toast ([7e73969](https://github.com/www-zaq-ai/zaq/commit/7e7396948e2afbf3cb59b42f7b2315ea42076ae2))
* **web:** fold skill resource modal into ModalUpload behind opt-in props ([50da604](https://github.com/www-zaq-ai/zaq/commit/50da604667a786c266feb8eeaa86e812d0708ccc))

## [0.16.0](https://github.com/www-zaq-ai/zaq/compare/v0.15.0...v0.16.0) (2026-07-27)


### Features

* **channels:** deliver telegram messages as rich markdown for table support ([27000f6](https://github.com/www-zaq-ai/zaq/commit/27000f63341d2f03036633cac36a7028e16c7742))
* convert reactions to feedback rating ([cfd9481](https://github.com/www-zaq-ai/zaq/commit/cfd9481244aa48efe256b4d084d1e207221a43c5))
* **data source:** add a watcher to data sources - phase 4 [Ingestion] Generic UI for external Data Sources ([fa6ad61](https://github.com/www-zaq-ai/zaq/commit/fa6ad611beb781c2419f71261050a09195abf196)), closes [#486](https://github.com/www-zaq-ai/zaq/issues/486)
* **ingestion:** replace metadata column mirrors with source locators ([5183c47](https://github.com/www-zaq-ai/zaq/commit/5183c47263b1d25d53ae7f479620bd64bacd5e3b))


### Bug Fixes

* **channels:** default nil message_format to markdown so it stamps a format ([84a4c7f](https://github.com/www-zaq-ai/zaq/commit/84a4c7fd06e265717071dbf92c1de6add1e63133))
* **channels:** repair reaction ingress across telegram and mattermost ([b9e3a6b](https://github.com/www-zaq-ai/zaq/commit/b9e3a6be73dfeeb941e27f2b81255155b7c760cf))
* **channels:** stamp :markdown format so telegram renders rich messages ([e51b2b6](https://github.com/www-zaq-ai/zaq/commit/e51b2b6cb2612e1604c1a1200a265480c950372e))
* **chore:** install firefox and webkit browsers on cached e2e runs ([8a804cb](https://github.com/www-zaq-ai/zaq/commit/8a804cbff348137b4b09449634284adfd906f34a))
* include missing state.ex changes ([f8ad846](https://github.com/www-zaq-ai/zaq/commit/f8ad846b450a03b63e69c28c574f72dd4f3b66a9))
* **ingestion:** Action icons hover over file name instead of next to it ([49e4c92](https://github.com/www-zaq-ai/zaq/commit/49e4c92ba2640f1ae249de1616feae31b1f07416))
* **ingestion:** keep table header when packing rows with empty entries ([431d7d3](https://github.com/www-zaq-ai/zaq/commit/431d7d31b9dbbe9a3b3c4be99570feb28c917577))
* **ingestion:** pack section chunks by path and add source locators ([7e9acae](https://github.com/www-zaq-ai/zaq/commit/7e9acae9bbc928c98e6a54004a7c07f7f9ecb9b5))
* **ingestion:** provide wider space for the filename so it is always visible and clickable ([02eee6c](https://github.com/www-zaq-ai/zaq/commit/02eee6ca06d84f0a083b44ac79411cbfdf96ea0a))
* **test:** stabilize NodeRouterMock stub in batch trigger integration test ([0a026a8](https://github.com/www-zaq-ai/zaq/commit/0a026a8f92f816a2b596952edece6223501b8972))
* **test:** target modal header close in AI credential modal test ([af1e470](https://github.com/www-zaq-ai/zaq/commit/af1e4709cc5744b95f41b3f3cc8d3cad275527f9))


### Refactoring

* **bo:** design, increase contrast in dark mode ([09229fb](https://github.com/www-zaq-ai/zaq/commit/09229fb397dae8bcbb454d7f7b27f91a3c68acc2))
* **bo:** migrate BOModal form_dialog to token-backed modal shell ([f472432](https://github.com/www-zaq-ai/zaq/commit/f4724323e8509dec3fcd29bedc522bb363ef7379))
* **bo:** unify BOModal header across shell and dialog variants ([bebad47](https://github.com/www-zaq-ai/zaq/commit/bebad471b5d9547e8a19fa6c90730d63460f07bc))
* **channels:** keep telegram rich-message format out of the bridge ([10174d0](https://github.com/www-zaq-ai/zaq/commit/10174d08261ab9b9b505f65e61a885a24288cab3))
* **channels:** route reactions through Chat and unify rating path ([19b44b2](https://github.com/www-zaq-ai/zaq/commit/19b44b2bbe607555cddd28176bba8ac0827c88aa))
* **helpers, comments:** use helper function to avoid redeclaring shared utils, added docs to clarify intent ([a9ed457](https://github.com/www-zaq-ai/zaq/commit/a9ed457d5f9bd191168d5097993b5c3d33a87589))
* **ingestion:** drop start_offset/end_offset chunk locators ([dd03de5](https://github.com/www-zaq-ai/zaq/commit/dd03de56010754e9753022315283e06f13de1ae6))
* **ingestion:** drop unused chunk id field from chunk struct and payload ([64498cb](https://github.com/www-zaq-ai/zaq/commit/64498cb78160021362f203b7eff9803c14f34bd1))
* move reaction-to-rating mapping into JidoChatBridge ([345b848](https://github.com/www-zaq-ai/zaq/commit/345b848d3df8a536d603050a73f9f1417a016b3c))
* reorganize reaction rating flow ([518b7d0](https://github.com/www-zaq-ai/zaq/commit/518b7d0a54dcedbe8534a5f9a274a74409d11e20))
* **storybook:** add live chart previews to Charts story ([08a0381](https://github.com/www-zaq-ai/zaq/commit/08a0381ebd8194577197cb52133aeb183627ee3a))
* **storybook:** migrate BOModal previews and consolidate modal stories ([0b32641](https://github.com/www-zaq-ai/zaq/commit/0b32641232211de4467756e26e92f941b9f30a73))
* **storybook:** move Empty State and Embedding Banner stories ([b24f37f](https://github.com/www-zaq-ai/zaq/commit/b24f37fd2cbf24798f8cdd8827a907482587ab11))
* **storybook:** update BOModal form_dialog and iframe previews ([d96e0ea](https://github.com/www-zaq-ai/zaq/commit/d96e0eafd9e816407a4b5ec64b521e108799b064))

## [0.15.0](https://github.com/www-zaq-ai/zaq/compare/v0.14.0...v0.15.0) (2026-07-20)


### Features

* **action:** new action to persist message into conversation history ([403a301](https://github.com/www-zaq-ai/zaq/commit/403a3010a9e385fd5f40b08da5ffb5ad3d2f575b))
* **Actions:** Schedule an action execution ([f496600](https://github.com/www-zaq-ai/zaq/commit/f4966007ffd34ddb3035c4c49ec0adb67cadc233)), closes [#593](https://github.com/www-zaq-ai/zaq/issues/593)
* add system timezone handling with GMT offset config and timezone-aware rendering ([b171971](https://github.com/www-zaq-ai/zaq/commit/b1719719c61b5b24027327d931fdb116eade271c))
* **agent:** add configurable agent skills with BO management UI ([0c54208](https://github.com/www-zaq-ai/zaq/commit/0c54208ef32f250004bea2c396306ad9e3c2ab77))
* **agent:** add split tool and enrich leads email drafting workflow ([0113a7e](https://github.com/www-zaq-ai/zaq/commit/0113a7e6d83abdefad9c7a9528e236e21420a2ba))
* **agent:** add web_browsing action bridging the agent-browser CLI ([6c449c4](https://github.com/www-zaq-ai/zaq/commit/6c449c4489d394932c9b8e71c2ceb7247f85b3b2))
* **agent:** extract Command runner and add web_browsing verify/timeout ([951352c](https://github.com/www-zaq-ai/zaq/commit/951352c3bd0269fb99dabe9e632c45e07ad1313f))
* **agent:** let run_agent carry context turns and token budget to the agent ([19fddac](https://github.com/www-zaq-ai/zaq/commit/19fddacff58073c44833bffecc418232ed018b4d))
* **agent:** rebuild skills on progressive disclosure with load_skill tool ([7a5b74c](https://github.com/www-zaq-ai/zaq/commit/7a5b74ccd3dfb595cbbacad0856b9798202df7e9))
* **agent:** support list concatenation and cascade-aware placeholders in concat ([e659237](https://github.com/www-zaq-ai/zaq/commit/e659237f41e92941963c962c8a9b2704b88140e0))
* **agent:** unify conversation history to role/content vocabulary ([472b2d3](https://github.com/www-zaq-ai/zaq/commit/472b2d31f4e19a4f11c82c8d8885fc0d8fcfad92))
* **AI provider:** support ChatGPT Plus and Pro subscriptions [[#590](https://github.com/www-zaq-ai/zaq/issues/590)](https://github.com/www-zaq-ai/zaq/issues/590) ([67f49ea](https://github.com/www-zaq-ai/zaq/commit/67f49ea7fb3b263fd99bcc7195a256447ff37887))
* **bo:** add DesignSystem.StatusDot for active/inactive and count badges ([a81f588](https://github.com/www-zaq-ai/zaq/commit/a81f58800f43dcdd0a9f43b10ba7ab45e354fa84))
* **bo:** add table selection bar and migrate workflows list to DS table ([f493e31](https://github.com/www-zaq-ai/zaq/commit/f493e31a0edf551d04081a840ce65190c17543f2))
* **bo:** add table selection bar and migrate workflows list to DS table ([dfc7cfe](https://github.com/www-zaq-ai/zaq/commit/dfc7cfed945a3d9cfd4865d764d35ec217b73b36))
* **data source:** connect data source to ingestion pipeline ([135f8ea](https://github.com/www-zaq-ai/zaq/commit/135f8ea8bdcbcfe310378d3f58938f00d3d1bf4e))
* **ds:** generalize Toggle for multi-choice segmented control ([e359efe](https://github.com/www-zaq-ai/zaq/commit/e359efe2f5f6a9b2d8a99a3a4e32fcbf1edc059e))
* **engine:** add "incomplete" run status for pruned-terminal workflows ([3bc5861](https://github.com/www-zaq-ai/zaq/commit/3bc5861d99d7c99c8b9ac4d0ccd4211aae78df8d))
* **engine:** add date/datetime comparison support to workflow conditions ([525c838](https://github.com/www-zaq-ai/zaq/commit/525c8387c22e1d70ee5ec81aea999f680c172441))
* **engine:** thread proactive emails via RFC Message-ID and In-Reply-To ([1a65d04](https://github.com/www-zaq-ai/zaq/commit/1a65d0423e545f123576c993cc87af9c2bc5da1c))
* **Ingestion:** Make Data sources files list accessible through the ingestion page ([9eb90ee](https://github.com/www-zaq-ai/zaq/commit/9eb90eec75011e657524f0d5897eb2ac9ce5befb))
* **live:** add markdown editor, skill mcp endpoints, unify bo tables ([e92ef0b](https://github.com/www-zaq-ai/zaq/commit/e92ef0b8fb8811ddf5ad9e7416dd8cf49bf38e49))
* **live:** render agent info and type badges in workflow dag nodes ([7ba295b](https://github.com/www-zaq-ai/zaq/commit/7ba295b7aa3a7839b9fc201a5822358724b27063))


### Bug Fixes

* **agent:** address review comments for web_browsing action ([c484803](https://github.com/www-zaq-ai/zaq/commit/c484803ba68272279c042ed433b15facd03e40b8))
* **agent:** address skills and fix model dropdown positioning ([59dcf47](https://github.com/www-zaq-ai/zaq/commit/59dcf4717b7376131ff9f82c6372a278cda2c373))
* **agent:** enforce context_max_size token budget on seeded context ([c400990](https://github.com/www-zaq-ai/zaq/commit/c4009902b60031861146a7b576a76dd42e251c24))
* **agent:** map incomplete provider responses to unavailable message ([1ffe405](https://github.com/www-zaq-ai/zaq/commit/1ffe405c161ef7f41739e239831a9cde9f923b88))
* **agent:** register zaq_router as real ReqLLM provider and gate its models on auth ([fc0b014](https://github.com/www-zaq-ai/zaq/commit/fc0b0148454bba9d914e897a407f21d4e5e1eb94))
* **bo:** handle ingestion upload errors in consume callback ([6e240b1](https://github.com/www-zaq-ai/zaq/commit/6e240b17a907884a1223c83a6467f3dd1393f021))
* **channels:** bootstrap email sub-provider configs on cold start ([3ad598e](https://github.com/www-zaq-ai/zaq/commit/3ad598e47ccf7c5d0248c6e66d9f6ef7c0fa442b))
* **channels:** normalise sub-providers so imap replies convert markdown to html ([f2ea258](https://github.com/www-zaq-ai/zaq/commit/f2ea258898bf0566e49d605999b2f29efafa6cef))
* **email:** [Channels] Communication email from name is not respected ([4ae0beb](https://github.com/www-zaq-ai/zaq/commit/4ae0beb0f879d3d1af716c4500d896799e11f3c3)), closes [#600](https://github.com/www-zaq-ai/zaq/issues/600)
* **engine :** Unify email threading around stored conversation anchors ([3aff7ec](https://github.com/www-zaq-ai/zaq/commit/3aff7ece73d770241da09703b6bdb63185f3ddc5))
* **engine:** handle "incomplete" status in broadcast and interrupt guards ([9af8b36](https://github.com/www-zaq-ai/zaq/commit/9af8b360ceb5274417646e71b4b50ab55a1ff3f4))
* **engine:** pass structs through edges, fail runs on edge crashes ([f0efa81](https://github.com/www-zaq-ai/zaq/commit/f0efa81441f8f01bf2c0525af0b1da415800447b))
* **engine:** record email threading anchor on the notification log ([132df7f](https://github.com/www-zaq-ai/zaq/commit/132df7fd2b172d51286814676954fca270c8b768))
* **engine:** remove run trace and split tool ([78ff2f7](https://github.com/www-zaq-ai/zaq/commit/78ff2f7ea40ed3f6f7c8a4cdfaf93ebd405b5c32))
* **ingestion:** store chunks verbatim, embed section-path context ([fe8a995](https://github.com/www-zaq-ai/zaq/commit/fe8a995994b2ff1c79ba17c5566ffd81942dd203))
* **migrations:** renumber threading migration to resolve version collision ([612869d](https://github.com/www-zaq-ai/zaq/commit/612869d6bfd42d3e7c2a21eff356fc88f26a874c))
* **Utils:** Map Utils read_any/2 carry false as a value not as nil ([2bf9f4d](https://github.com/www-zaq-ai/zaq/commit/2bf9f4d066819b7bd5961c869b795ef190682cb0))


### Refactoring

* **agent:** seed run_agent context via opts as prebuilt AIContext ([457a27c](https://github.com/www-zaq-ai/zaq/commit/457a27c9cc12a5a590d5429b2d1d46936c819fe7))
* **AI providers:** align UI and data feeding for updated management and design system component use ([7b4af7b](https://github.com/www-zaq-ai/zaq/commit/7b4af7bcfdaadb6645ca6df95bc6e1a94d866122))
* **bo:** complete People master pane design-system migration ([b882cc0](https://github.com/www-zaq-ai/zaq/commit/b882cc0e75d402d05143b06b2a9c2b1028578a43))
* **bo:** extract agents table and migrate section wrapper to zaq styles ([f66d685](https://github.com/www-zaq-ai/zaq/commit/f66d685cc3ca3a03bbfd2fcd4bd6c5a8a611bb85))
* **bo:** migrate dashboard services table to DesignSystem.Table ([90e1211](https://github.com/www-zaq-ai/zaq/commit/90e1211c02ce043382d8472fb07d1f078b724266))
* **bo:** migrate ingestion file browser to DesignSystem.Table ([dac7e14](https://github.com/www-zaq-ai/zaq/commit/dac7e149442ff458b84dc821ccbb797873800583))
* **bo:** migrate people list to DS table components ([914f8c6](https://github.com/www-zaq-ai/zaq/commit/914f8c6c805ee9aaec96e4075a794408e408ca59))
* **bo:** move ingestion upload into BOModal and stack chrome bands ([9bae55e](https://github.com/www-zaq-ai/zaq/commit/9bae55eaf41036d4d34739fef0304ff4702df011))
* **bo:** replace chat agent select with SearchableSelect ([7a80fc5](https://github.com/www-zaq-ai/zaq/commit/7a80fc509c6b5427dfb671e8bb5c9378a00ac674))
* **bo:** replace ingestion job status chips with Toggle ([358d867](https://github.com/www-zaq-ai/zaq/commit/358d867cefc4c44b2c09a61b4b5c409200dd5941))
* **bo:** replace users table with DesignSystem.Table ([d633b1e](https://github.com/www-zaq-ai/zaq/commit/d633b1e27bbd5d4ca5ee58ed01a8401859a7d2a6))
* **bo:** streamline ingestion file browser toolbar layout ([160f61e](https://github.com/www-zaq-ai/zaq/commit/160f61e7e6097044a4e144b6ce4c7b774af34cbd))
* **bo:** tokenize SimplePagination and migrate People tabs to Toggle ([28b7135](https://github.com/www-zaq-ai/zaq/commit/28b713500df4839b77de5ae3fadebdc1baadee0b))
* **bo:** unify ingestion sources in Toggle with channel icons ([c83af29](https://github.com/www-zaq-ai/zaq/commit/c83af293c162f42cb581e4b4f7d9383b5bf1a866))
* **channels:** compute conversation identity and SMTP delivery channel-side ([27ff1ed](https://github.com/www-zaq-ai/zaq/commit/27ff1ed62e5e50ea71fe254a923d56090d146217))
* **channels:** move email threading mechanics into EmailBridge ([a1bac47](https://github.com/www-zaq-ai/zaq/commit/a1bac47230afa05d5f1307fc77458860442c5b80))
* **channels:** store single generic threading anchor, drop email residue ([1663e9e](https://github.com/www-zaq-ai/zaq/commit/1663e9e55a796f4c5b2d53914141db626d3885b8))
* code review comments ([3f8a704](https://github.com/www-zaq-ai/zaq/commit/3f8a704f1231af64ee031cbc882a6986e84554e2))
* design changes to btn tertiary ([565ba30](https://github.com/www-zaq-ai/zaq/commit/565ba30b7b6be00339888540a7b3f7fe5c8dbce1))
* design update of BO_layout title class ([6223c6a](https://github.com/www-zaq-ai/zaq/commit/6223c6adbfa44987b6c63adfd49e4aa7c2b4b11e))
* **ds:** apply zaq-text-body to Toggle segment labels ([6658e3f](https://github.com/www-zaq-ai/zaq/commit/6658e3f6f8a2ef6e9f279b9ebe4aa5bd6685e8fc))
* implement code review comments to add global helper and document intent ([e5792cd](https://github.com/www-zaq-ai/zaq/commit/e5792cda6ebc8ca59a46555a088e5eebfba5b82b))
* increase DRY on metadata_value map, make codex oauth app id configurable ([7b47bb6](https://github.com/www-zaq-ai/zaq/commit/7b47bb626951ede10c30eafe1b5790a08647a52c))
* **ingestion,ui:** code review on ingesting daya source files ([dede25d](https://github.com/www-zaq-ai/zaq/commit/dede25dc1508a31e3f847bf616fbdace9f91acdf))
* **ingestion:** N+1 in permissions fetching and edge case handling ([0c70ab9](https://github.com/www-zaq-ai/zaq/commit/0c70ab94e5dbf0ed32648b0e482e836aa428344c))
* **live:** migrate agents and skills BO pages to zaq design tokens ([988e43e](https://github.com/www-zaq-ai/zaq/commit/988e43eca2ec163d0f0411602eb60cdbb5f9e6b6))
* **notification:** move notification from async to inline ([15bfb6c](https://github.com/www-zaq-ai/zaq/commit/15bfb6ce710fa3994a7cf1acebf8b386235cce71))
* remove unnecessary slop in Bridge, make ChannelConfig return standard provider for config ([7b31351](https://github.com/www-zaq-ai/zaq/commit/7b313513eb26a100ffec140e3b0e9a983977cfed))

## [0.14.0](https://github.com/www-zaq-ai/zaq/compare/v0.13.0...v0.14.0) (2026-07-03)


### ⚠ BREAKING CHANGES

* **workflows:** make map an internal-only node type, author iteration via Batch

### Features

* add ZaqWeb.Select component with zaq-control-select styling ([efebe54](https://github.com/www-zaq-ai/zaq/commit/efebe54a9bde3801283fa35384c2a5d3b9b90708))
* **agent:** add single-cell sheet updates and integer-coercing increment tool ([96426d2](https://github.com/www-zaq-ai/zaq/commit/96426d2bfca2f805c07fff6115867663f8a2273d))
* **agent:** add workflow, people, accounts, and sheets tools with engine edge routing ([c499835](https://github.com/www-zaq-ai/zaq/commit/c499835fbb0d55cc34bd928d5e82ed87ba12c876))
* **agent:** isolate run_agent per workflow run/step and forward actor ([d07af39](https://github.com/www-zaq-ai/zaq/commit/d07af39e8677323109a29ff199bee9e0d65da997))
* **agent:** make dispatch_event a usable tool with optional input, destination, and cascade forwarding ([aea8d8b](https://github.com/www-zaq-ai/zaq/commit/aea8d8bc1ee4e1755d30e027d33304f23658a0cc))
* **agent:** wire trusted identity into fetch_history conversation recall ([19ce3fa](https://github.com/www-zaq-ai/zaq/commit/19ce3fa5a93833aad793011e45e6fcb564c7a86c))
* **channels, workflow:** enable workflow on communication channel messages ([502b5a8](https://github.com/www-zaq-ai/zaq/commit/502b5a8f47639d4cb064bc56e9852577ae46cd6f))
* **channels:** route incoming messages to agent or simply fire an event with no-op - [channels]: trigger a workflow ([10be048](https://github.com/www-zaq-ai/zaq/commit/10be04826c8420c7e2e86e59563bf238d66866bc)), closes [#503](https://github.com/www-zaq-ai/zaq/issues/503)
* **datasources:** connect data source records to ingestion UI to list docs and navigate - phase 2 of [Ingestion] Generic UI for external Data Sources [#486](https://github.com/www-zaq-ai/zaq/issues/486) ([3bc8ab3](https://github.com/www-zaq-ai/zaq/commit/3bc8ab33c94187c51db14d9a69de7dc08d97a46b))
* **engine:** add batch field detection and scoped node preparation in dag builder ([94ca583](https://github.com/www-zaq-ai/zaq/commit/94ca583e1d150144809f50944145acf4f1dc9374))
* **engine:** add cron trigger scheduling with DynamicCron and worker ([184f7ce](https://github.com/www-zaq-ai/zaq/commit/184f7cee25d8a387d6a71816d172345a158219d2))
* **engine:** add human-in-the-loop approval flow with approve/reject run lifecycle ([d9cb2c5](https://github.com/www-zaq-ai/zaq/commit/d9cb2c5b22350f193cfbba2b999679ba66df1e0c))
* **engine:** add map iteration primitive, migrate Batch onto it, drop Iterate ([2df07c6](https://github.com/www-zaq-ai/zaq/commit/2df07c64cfa36e3690308fa78410a5e43b9754ff))
* **engine:** add trigger management API handler and list_triggers_with_workflows_and_recent_runs ([5efcd0b](https://github.com/www-zaq-ai/zaq/commit/5efcd0bdeeabfcdfaa4360829dded081540b7faf))
* **engine:** add workflow composition primitive and map node type ([336e185](https://github.com/www-zaq-ai/zaq/commit/336e185f9db552e0d52fa93d8487a695edc3ad95))
* **engine:** add workflow node behaviour and in-memory prepared run DAG ([59e8af5](https://github.com/www-zaq-ai/zaq/commit/59e8af54a0a37a7eaec6592c3d8fa53495ac3c89))
* **engine:** cascade action results through workflow edges for cross-step conditions ([1b6345b](https://github.com/www-zaq-ai/zaq/commit/1b6345b7873f18ca81d58919e112c94d0a6ea21d))
* **engine:** dispatch workflow lifecycle events via NodeRouter on run transitions ([07ee112](https://github.com/www-zaq-ai/zaq/commit/07ee1124baf0be01f6e10d9dd304e3450b0fb3bc))
* **engine:** distinguish graceful shutdown from crash on workflow runs ([8404e43](https://github.com/www-zaq-ai/zaq/commit/8404e43cc7f663109acff8f7032598cc1e18acdb))
* **engine:** support optional trigger on workflow import ([c2fb0a7](https://github.com/www-zaq-ai/zaq/commit/c2fb0a758943271008cc672fc88eb653c05b72d1))
* **engine:** validate edge endpoints and connectivity in composition ([6d9a478](https://github.com/www-zaq-ai/zaq/commit/6d9a478330bebd15eebb02de5afb26da1a481eb4))
* **engine:** validate workflows at save and run prepared DAGs ([b2dd8cd](https://github.com/www-zaq-ai/zaq/commit/b2dd8cdd830e737c03a92d0a9dfcb5f0cd7b9120))
* **engine:** workflow engine improvements and Credo complexity fix ([8e953c1](https://github.com/www-zaq-ai/zaq/commit/8e953c144be61bf2a5a6beb0f0a023c3fa0482c4))
* **live:** add triggers BO page with components, routing, and test coverage ([1af895b](https://github.com/www-zaq-ai/zaq/commit/1af895bba1cbeda07759d8a5d87bd989e8395fb8))
* **live:** add virtual start origin node with trigger input card to run view ([29f9d3b](https://github.com/www-zaq-ai/zaq/commit/29f9d3b9cfd9a8508249e303e5eafc437862219a))
* **live:** add workflow BO screens and action result input tracking ([f80fd66](https://github.com/www-zaq-ai/zaq/commit/f80fd66ea4fae5fe60fb426c8190c7985bce28e0))
* replace native select with searchable_select panel (searchable=false) for styled dropdown ([d1e869f](https://github.com/www-zaq-ai/zaq/commit/d1e869fef16fb09c70ab9df291913782f7867b9d))
* **web:** surface agent traces on workflow run step cards ([875472d](https://github.com/www-zaq-ai/zaq/commit/875472d936fe57fe26123d131b6812a82ed73e25))
* **workflow:** add json tree hook and component, per-page selector, and status toggle ([6d838d1](https://github.com/www-zaq-ai/zaq/commit/6d838d111dbe81e5d5c50c14dfcc6fd6a374612e))
* **workflows:** add BO pages for workflow list, detail, and run log trail ([81e88d7](https://github.com/www-zaq-ai/zaq/commit/81e88d78e5c8d76e93e56e25c52fe6fc169d995e))
* **workflows:** add BO workflow pages with DAG visualisation, trigger icons, run/delete actions, and ([cc1e9b3](https://github.com/www-zaq-ai/zaq/commit/cc1e9b34650fe8126c8b9a12560418e7f410774a))
* **workflows:** add cancellation support, structured run lifecycle, and BO run/detail UI improvements ([0c09373](https://github.com/www-zaq-ai/zaq/commit/0c0937325f332bef45fe45f46caf5431a3a13a53))
* **workflows:** add conditional edge routing, action wrapper, and full test coverage ([34b4fe1](https://github.com/www-zaq-ai/zaq/commit/34b4fe153393e621266d7aec114145cb92750c6b))
* **workflows:** add EdgeCondition.changeset/1 and consolidate condition validation ([97a030e](https://github.com/www-zaq-ai/zaq/commit/97a030eebd206d3826b23aa0f22543821ca99df4))
* **workflows:** add HITL dag styling, trigger icon derivation, run-now button, and test coverage ([2d87a9a](https://github.com/www-zaq-ai/zaq/commit/2d87a9a039134b053c2b4ef1d06b4ed5c007baa8))
* **workflows:** edges as conditional data-connector routes with full coverage ([3f4596e](https://github.com/www-zaq-ai/zaq/commit/3f4596e421b283f69c61725d7d395ec71d5a4540))
* **workflows:** make condition halt failures human-readable in run view ([6f4cfa7](https://github.com/www-zaq-ai/zaq/commit/6f4cfa7b5b44918b14704f743d9f8b7f5519b635))
* **workflows:** support jsonc imports and fixes [#513](https://github.com/www-zaq-ai/zaq/issues/513) ([da4e125](https://github.com/www-zaq-ai/zaq/commit/da4e1253275751be94582806f53f461f3188f2db))


### Bug Fixes

* **action:** add metadata when loading history messages ([de01e43](https://github.com/www-zaq-ai/zaq/commit/de01e430bdaaed2d34f4e431f3d8d004635e2821))
* **action:** correctly extracting rows with trailing headers and empty values - fixes [#515](https://github.com/www-zaq-ai/zaq/issues/515) ([70179e0](https://github.com/www-zaq-ai/zaq/commit/70179e02439619aa4e535b9e7ee5ca67df7de928))
* **actions:** add metadata about headers information in extract_rows - fixes [#512](https://github.com/www-zaq-ai/zaq/issues/512) ([681d767](https://github.com/www-zaq-ai/zaq/commit/681d767705985ceedf784a0a7e5c97b151bf4204))
* **actions:** delegate increment action to jido_action catalog ([afe70a2](https://github.com/www-zaq-ai/zaq/commit/afe70a2aaa1ac6deb159b7c8f041dade669b8576))
* **agent:** route RunAgent to executor and authorize machine runs ([42b599a](https://github.com/www-zaq-ai/zaq/commit/42b599a82359507e672018832fd234896ce9141c))
* **agent:** update tool module refs to namespaced paths and sync tests ([2198ee0](https://github.com/www-zaq-ai/zaq/commit/2198ee00b52a41e36ee2ee4547c263339450fbb6))
* **channels:** display errors on BO on gateway failures ([75399f4](https://github.com/www-zaq-ai/zaq/commit/75399f410f079194e6893c4862689ce05edd2840))
* **datasource:** normalize parent_id to jido_connector when creating documents ([7d17e85](https://github.com/www-zaq-ai/zaq/commit/7d17e85f27e6c4c711c476d62f220775fa8ec01c))
* **engine:** auto-recover orphaned workflow runs on driver death ([5f6776d](https://github.com/www-zaq-ai/zaq/commit/5f6776dc61094ef34455083ad08525ed8cb55a64))
* **engine:** capture real reason for orphaned workflow step failures ([3982a91](https://github.com/www-zaq-ai/zaq/commit/3982a917a5a59a564a78f588a599048225b5f102))
* **engine:** make pause_run immediate — kill agent, freeze step_run duration, broadcast updates ([7fac7a8](https://github.com/www-zaq-ai/zaq/commit/7fac7a8feeefc576af3f5700c4aa593d3edb51f6))
* **engine:** make workflow event dispatch and triggering reliable ([e42761a](https://github.com/www-zaq-ai/zaq/commit/e42761a11c6a04615f62dcbfc4b5e9f95ffbdfa1))
* **engine:** register RunRegistry in supervisor and test helper ([6628ca7](https://github.com/www-zaq-ai/zaq/commit/6628ca7d8eb06e3c29ed6cf76e5294cd401f13b9))
* **engine:** remove duplicate RunRegistry startup and fix related test warnings ([85c4444](https://github.com/www-zaq-ai/zaq/commit/85c4444dea1b7facf1f222f911c434fbbe398ef4))
* **engine:** run each batch iteration fully before the next fans out ([f81a1b0](https://github.com/www-zaq-ai/zaq/commit/f81a1b08f52053b8fe89612dd2cbe75f46e409b1))
* **engine:** scope shutdown sweep to local runs and harden async launch and fact lookup ([d1a1e13](https://github.com/www-zaq-ai/zaq/commit/d1a1e139713773673e5cb88d6e652eabcfadfb1a))
* **live:** prevent inline team-create from crashing assign_team_select ([060358b](https://github.com/www-zaq-ai/zaq/commit/060358b14d5679a69ed1957b2e7e550c2dddac02))
* **live:** run workflows off-channel to survive duplicate_join interrupt ([b1294f8](https://github.com/www-zaq-ai/zaq/commit/b1294f837ebdce344ce48c0482163d9e0b9e5065))
* **mattermost:** indicate bot should join a team, support private, dm and grouped dm channel types ([891d3d1](https://github.com/www-zaq-ai/zaq/commit/891d3d1f744532eee40816b32e101952a5450c56))
* **notification:** ability to send DM to channels [Action] Notify person is not honoring priorities ([eac2c78](https://github.com/www-zaq-ai/zaq/commit/eac2c78a7795fd3efc6e2e7ccf22bbcae56f3aaf)), closes [#524](https://github.com/www-zaq-ai/zaq/issues/524)
* **notification:** align email:smtp and email:imap for one single config path - [Action] Send notification message formatting is skipped ([f959525](https://github.com/www-zaq-ai/zaq/commit/f95952502c2496645c58cb6852bdf244ba19c384)), closes [#547](https://github.com/www-zaq-ai/zaq/issues/547)
* **web:** make conversation history table and filters responsive ([1dff5ef](https://github.com/www-zaq-ai/zaq/commit/1dff5ef5bd8379020349717c69c34a12e26773be))
* **workflow:** adjust channel message event name ([f2d2264](https://github.com/www-zaq-ai/zaq/commit/f2d2264438f31a43e200f720b160d6799a8e7699))
* **workflow:** remove phantom Iterate marker for explicit Batch delivery ([5eb3d91](https://github.com/www-zaq-ai/zaq/commit/5eb3d912d2aebaf2561e8450c3ac01ced53009b6))
* **workflow:** remove trigger page and add it to workflow ([8619408](https://github.com/www-zaq-ai/zaq/commit/86194085c1115837826d96a0bb200561f5ce97a4))
* **workflows:** add start namespace for trigger-to-first-node mapping ([1926c08](https://github.com/www-zaq-ai/zaq/commit/1926c087d119c290a4b119ef0847022be0293c8a))
* **workflows:** handle temporarily added events in triggers add popin - fixes [#514](https://github.com/www-zaq-ai/zaq/issues/514) ([2097d1b](https://github.com/www-zaq-ai/zaq/commit/2097d1badd77e33a11a523accca90930362ba8ac))
* **workflows:** make map an internal-only node type, author iteration via Batch ([9a1bd51](https://github.com/www-zaq-ai/zaq/commit/9a1bd517510c97939f30ead2b1dccfd5943baed9))


### Refactoring

* (BO) design migrate Metric card ([3b29b0e](https://github.com/www-zaq-ai/zaq/commit/3b29b0e73ea86a1f800dfb2e2d6cc3cddb2fa070))
* (BO) design migrate theme toggle in header ([33b6ef2](https://github.com/www-zaq-ai/zaq/commit/33b6ef21602210406c5528ba8b20b28bddfd7766))
* (BO) design migration and unification of component upsell card ([32fafe1](https://github.com/www-zaq-ai/zaq/commit/32fafe1d81dc743740c1637173d4581366eccf64))
* (BO) design migration diagnostic card ([c0f5ede](https://github.com/www-zaq-ai/zaq/commit/c0f5ede845b9871140bbd2e814c6125b0cf7b7a6))
* (Storybook) component organisation - removing unused components. ([91fefd8](https://github.com/www-zaq-ai/zaq/commit/91fefd8cb8a48aa7e5e597388f1af96fb3b15f19))
* (Storybook) fix dashboard service status table ([0140ae7](https://github.com/www-zaq-ai/zaq/commit/0140ae7c08e124cdc6db126bffff615149f89e49))
* add DesignSystem.Table list and grid with Storybook docs. ([78c8ffa](https://github.com/www-zaq-ai/zaq/commit/78c8ffa4132fff8f90958bc7c7e0f53477da8ed6))
* add hover and active (open) states to combobox trigger and select controls ([c50dd45](https://github.com/www-zaq-ai/zaq/commit/c50dd45111a800c1aef236a7d9111226fef12488))
* add semantic layout spacing tokens and layout.css utilities ([bcc041e](https://github.com/www-zaq-ai/zaq/commit/bcc041e5cb6ad61082c21a64181d3623c4db8473))
* **agent:** reference workflow agent by id via channel selection path ([55201f5](https://github.com/www-zaq-ai/zaq/commit/55201f5284f7d9c5c0b5aaba39f368b207c346a9))
* **agent:** resolve workflow agent selection on agent node ([31d1e6a](https://github.com/www-zaq-ai/zaq/commit/31d1e6afc7de9e5e112de53d986e7a5319136ba6))
* **agent:** reuse telemetry field sourcing, revert trace id suffix ([cb4acdb](https://github.com/www-zaq-ai/zaq/commit/cb4acdbd77ab50e54ff5045f6214fb05a7a1e7ec))
* align zaq-control-select height and padding with combobox trigger ([b045b65](https://github.com/www-zaq-ai/zaq/commit/b045b658b8b794f91fb5ef3e2858009ef704b635))
* **channels:** implement a process to monitor supervised listener and surface errors if any to feed listener status indication ([30deb94](https://github.com/www-zaq-ai/zaq/commit/30deb949691039aea5c767f71ac3faed8afa5338))
* **channels:** re-align code with new person/actor modules ([f5a8869](https://github.com/www-zaq-ai/zaq/commit/f5a88698463a2f42fc9fb5dfba9fd1d529388e64))
* clean input component to keep select a stand alone component ([13d9f80](https://github.com/www-zaq-ai/zaq/commit/13d9f8043232b53cfafe9da8dbb938ab58b143a1))
* consolidate BOModal Storybook docs with scrollable API reference ([7b8ee34](https://github.com/www-zaq-ai/zaq/commit/7b8ee34e9deec12a4713c1183e60f572127d1465))
* consolidate Input and SecretInput Storybook under Forms ([54deae7](https://github.com/www-zaq-ai/zaq/commit/54deae7113b05e408b78862d374651005449f65a))
* design migration for input to match design system ([8b154f3](https://github.com/www-zaq-ai/zaq/commit/8b154f30ab196f5d4a127c17ca4f95a19d852582))
* **engine:** decompose workflow tools and run contract per PR [#430](https://github.com/www-zaq-ai/zaq/issues/430) ([1e13c22](https://github.com/www-zaq-ai/zaq/commit/1e13c2298950a25af846f47f46acbc32d4c78b4f))
* **engine:** inject dependencies to make workflow modules testable ([46215b8](https://github.com/www-zaq-ai/zaq/commit/46215b89e4949cdd1ce0a19cc866def69fee0ccd))
* **engine:** replace string-ref pipeline lookup with inline node maps in DagBuilder ([46b2621](https://github.com/www-zaq-ai/zaq/commit/46b26214aa7c2add411eb1d111fa2233fd471e35))
* **engine:** revert google tool namespaces, rename StepApproval, dispatch via NodeRouter ([f5f4fc0](https://github.com/www-zaq-ai/zaq/commit/f5f4fc07293dcfc23e0be9f29289ddb69fe04b82))
* **ENV:** introduce new injectable Config module to load ENV and stabilize async tests ([a98cddd](https://github.com/www-zaq-ai/zaq/commit/a98cddd556fd8c029adf31f26c628efa5679da48))
* extract Checkbox as standalone DesignSystem component ([e5bd495](https://github.com/www-zaq-ai/zaq/commit/e5bd495552da7ad93d76691b8cbaa83f81b65ed3))
* extract components from dashboard page ([a1e9195](https://github.com/www-zaq-ai/zaq/commit/a1e9195be0c8cae45a942997d06581fa0cb2edac))
* extract DesignSystem.Button with variants and loading ([1a4becc](https://github.com/www-zaq-ai/zaq/commit/1a4becc9f03fa86cdb5de2f9c5086c8525f63f39))
* extract DesignSystem.Link with accent tone and storybook ([b783852](https://github.com/www-zaq-ai/zaq/commit/b783852f3a485f21cceca0a16e805e0b07533120))
* extract DesignSystem.MetricCard with optional link maps ([f029728](https://github.com/www-zaq-ai/zaq/commit/f029728d96cee0970ec4670c8aadedc241dbd735))
* extract Input and SecretInput from CoreComponents to DesignSystem ([83504ef](https://github.com/www-zaq-ai/zaq/commit/83504ef7bd758847ef6330771ef738f8897a9559))
* extract TabNav, SimplePagination, and EmptyState from people page ([fa4dd82](https://github.com/www-zaq-ai/zaq/commit/fa4dd82ffca2497dd60c97e63073d645ae6b8e13))
* extracting diagnostic card and status badge from bo_layout ([1d2a8d3](https://github.com/www-zaq-ai/zaq/commit/1d2a8d335205379efe06fe18af6239575f5ea301))
* fix design of tab nav component ([5374fb0](https://github.com/www-zaq-ai/zaq/commit/5374fb091a0684e5ce9225cd4d9a3d7d94106eac))
* fix documentation story of app_layout ([1132a1e](https://github.com/www-zaq-ai/zaq/commit/1132a1e162feb86a188eaedf9160507841b54845))
* improve Button story layout and icon rendering ([ad18338](https://github.com/www-zaq-ai/zaq/commit/ad183385d36695f682e957d49409e7ed6eb0b1a6))
* **Ingestion:** convert Zaq local items to Record struct. Phase 1 of supporting multiple data sources for ingestion ([59a63ad](https://github.com/www-zaq-ai/zaq/commit/59a63ad4a549ae2dde29477a48424934ba855ba1))
* **ingestion:** keep one path based on %Record{} and normalize at edges ([70b5a5e](https://github.com/www-zaq-ai/zaq/commit/70b5a5edec1cc45fc4ca141380e46cc314eb6940))
* **ingestion:** normalize sidecar inside Record attributes, surface errors, specs and docs ([0a11227](https://github.com/www-zaq-ai/zaq/commit/0a11227c6f19c7eaf1e14036782fce8610547172))
* isolate Storybook CSS in dev-only Tailwind build ([0569173](https://github.com/www-zaq-ai/zaq/commit/0569173277c61735116b88ba5d3650a727d7c95a))
* migrate BOModal confirm_dialog to design system tokens ([2528984](https://github.com/www-zaq-ai/zaq/commit/25289840c5d83f9e3b438227730546b18c828d8f))
* migrate checkbox component to design system tokens ([fdf4995](https://github.com/www-zaq-ai/zaq/commit/fdf49953077153b4f7940fa48c324a455fdb9ffe))
* migrate DesignSystem.Input textarea to zaq-control-text tokens ([8606c29](https://github.com/www-zaq-ai/zaq/commit/8606c29d7f53717b538d6890cd6fbaa906bc0125))
* migrate SecretInput to design tokens and drop password from Input ([50e600e](https://github.com/www-zaq-ai/zaq/commit/50e600e587e433e61db2c4bc2fd0ede7021166be))
* migrate TabNav to zaq design tokens and component Storybook ([c1012ab](https://github.com/www-zaq-ai/zaq/commit/c1012ab64de855b864967d37c35b8a5fb5d037eb))
* moving css classes to forms.css for cleaner documentation ([3f7f611](https://github.com/www-zaq-ai/zaq/commit/3f7f611495629029015d9216cfb821a10eeffe8b))
* neon animated border and soft focus glow on form controls ([d36eee1](https://github.com/www-zaq-ai/zaq/commit/d36eee180ca94ccf2d2bb76df4906aeb5af96eec))
* redesign the hover effect on drop downs ([c17bbd2](https://github.com/www-zaq-ai/zaq/commit/c17bbd292680731910b764aeb5e043d579b23bfe))
* reduce focus ring on combobox search input to accent border only ([b6041f8](https://github.com/www-zaq-ai/zaq/commit/b6041f8d32c48e76a5908704719f08a4e7b801b9))
* remove py-1 padding from searchable select options list ([629b11c](https://github.com/www-zaq-ai/zaq/commit/629b11c04c8e1bec4ed608f40eaf74480c631675))
* unify searchable select with form primitives and label layouts ([896aaab](https://github.com/www-zaq-ai/zaq/commit/896aaabfb726367611ff837e8ca1f45d5a306de4))
* update hover effect design on tertiary buttons ([d246d64](https://github.com/www-zaq-ai/zaq/commit/d246d643f1f73b9a01a977e2ba5de0ef5416e5aa))
* updating designs of input and select (including a compact version) ([d7fea4b](https://github.com/www-zaq-ai/zaq/commit/d7fea4b498b928fd1f956857d4fe5ac97015a862))
* **web:** extract agent trace panel into dedicated component ([17e5d24](https://github.com/www-zaq-ai/zaq/commit/17e5d24a8f780d6d8522435b0d03624180fc020e))
* wire DesignSystem.Link into metric overview sub-metric CTAs ([f01d727](https://github.com/www-zaq-ai/zaq/commit/f01d727b27bfd5d0d39721af3fed95704b616823))
* wire MetricOverview to DesignSystem.MetricCard ([122991b](https://github.com/www-zaq-ai/zaq/commit/122991b07c03f40bb527e3ad2eaf9134a11a92de))
* **workflow:** revert changes on update_sheet_values and support concat action ([1f0f924](https://github.com/www-zaq-ai/zaq/commit/1f0f9248a46db0987ba9f6a1171e8633ed93da8a))

## [0.13.0](https://github.com/www-zaq-ai/zaq/compare/v0.12.0...v0.13.0) (2026-06-18)


### Features

* **ingestion:** stream PDF image-to-text progress to BO jobs panel ([c83baed](https://github.com/www-zaq-ai/zaq/commit/c83baed5f8bb9fda7f6c12fc868b356303d61916))
* **onboarding:** record portal_registered consent for 409 email conflict ([604092b](https://github.com/www-zaq-ai/zaq/commit/604092bd9809dad481c2fa356fe0f48914887b43))


### Bug Fixes

* **channels:** display capabilities for all available channels (even if disabled or not configured) ([ffc9118](https://github.com/www-zaq-ai/zaq/commit/ffc9118375e6241c0407e4160201c257cbcebf2a))
* **channels:** normalize configs to ensure tokens are decrypted ([39f45ac](https://github.com/www-zaq-ai/zaq/commit/39f45ac21f7b25a2e4fee16b4a43d367d33577db))
* do not start the app if the SYSTEM_CONFIG_ENCRYPTION_KEY is not provided ([cc196c7](https://github.com/www-zaq-ai/zaq/commit/cc196c71f5ce791826eeac02c14bc638da3197e4))
* **ingestion:** keep dotted literals matchable in BM25 search ([30c9512](https://github.com/www-zaq-ai/zaq/commit/30c95125e5498ed6b810e7682c8c3ec21641b483))
* **ingestion:** preserve document headings by storing chunk title separately ([37ad45e](https://github.com/www-zaq-ai/zaq/commit/37ad45eedd8388b735ffc2454fb9318ac16d3315))
* **ingestion:** redact malformed progress lines and clamp prep indicator ([1bffa51](https://github.com/www-zaq-ai/zaq/commit/1bffa512cb11e83f6d5164b75932c1b60ef5c069))
* **ingestion:** volume base_path with default at volume base root ([dfced0e](https://github.com/www-zaq-ai/zaq/commit/dfced0e5cfca6c8b260fa9174efc0a04b2c38dd9))
* **live:** correct prep progress stage labeling and gate active prep jobs in O(1) ([a9065e1](https://github.com/www-zaq-ai/zaq/commit/a9065e1c93a55069229be925c1397418c8703f5e))
* **live:** prevent stale ingestion prep indicator on retry, straggler, and orphaned jobs ([f3b4151](https://github.com/www-zaq-ai/zaq/commit/f3b4151ae6255c0c19285845955592566c1ba95f))
* **onboarding:** scaffold zaq router credential on retry 409 conflict ([b8464e1](https://github.com/www-zaq-ai/zaq/commit/b8464e1eac22bb096bf785047c020723a99b289d))


### Refactoring

* (BO) chat shell layout and animation styles into a common css page ([dfd9302](https://github.com/www-zaq-ai/zaq/commit/dfd93024615d184b0445ccd2387f0f40d96e0e21))
* (BO) design migrate transcript component in chat page ([4fe0790](https://github.com/www-zaq-ai/zaq/commit/4fe0790fa3cc12987e138225d066cb1d9a3edf76))
* (BO) design migrate user bubble in chat ([602ae00](https://github.com/www-zaq-ai/zaq/commit/602ae009caa1932208378dd9b44a4ff46e56c538))
* (BO) design migration chat history sidebar ([6b48979](https://github.com/www-zaq-ai/zaq/commit/6b48979e90f00f5a0f12fd85a22345860abbc174))
* (BO) design migration composer element in chat ([ac9623f](https://github.com/www-zaq-ai/zaq/commit/ac9623f4d64fe393ea116522a41dcdd9c8bdf8a9))
* (BO) design migration header of chat ([58f4e17](https://github.com/www-zaq-ai/zaq/commit/58f4e1757a5fff813dd7ce791251bd5d50a11418))
* (BO) design migration of assistant bubble component and use cases ([4546f9d](https://github.com/www-zaq-ai/zaq/commit/4546f9dc1214fc29aca7f4dbeea53e744e7266cb))
* (BO) design migration of suggested prompts in chat page ([ca8001a](https://github.com/www-zaq-ai/zaq/commit/ca8001a9709d86a9a7e677a1257badbd625ee4f0))
* (BO) extract components from chat page ([14d6e35](https://github.com/www-zaq-ai/zaq/commit/14d6e35a3c456700e37dc787682f4d93654c0e5b))
* (BO) extract components from History page ([734345e](https://github.com/www-zaq-ai/zaq/commit/734345ea62c9a8a57b5911c9331afb1891e63a36))
* (BO) migrate design of status badge used in dashboard ([d987d4c](https://github.com/www-zaq-ai/zaq/commit/d987d4c7e911caf0fb095e8c282ed3b1a5d10692))
* (Storybook) adjuste stories of thumbs up/down/copy to show on assistant bubble ([f7619d7](https://github.com/www-zaq-ai/zaq/commit/f7619d7401a86cb4fbddff3f222130e64671c3c4))
* (Storybook) reorganising story documentation ([7ba4ee5](https://github.com/www-zaq-ai/zaq/commit/7ba4ee5e9cddf3c41ed31c779a642f2af7945522))
* **channels:** restore capabilities granularity and future proofing synthetic config ([2c4a1ea](https://github.com/www-zaq-ai/zaq/commit/2c4a1ea5f24c346aa95b2f51d1c44b29cfcf0f5a))
* **ingestion:** drop chunk title column and title generation ([ed949b9](https://github.com/www-zaq-ai/zaq/commit/ed949b95ab7643981607c756246f839693aa16ee))
* **ingestion:** make pdf/docx/xlsx converters injectable for testing ([1924326](https://github.com/www-zaq-ai/zaq/commit/19243261508b336acf9d337633d5ec2d546e3df4))
* **onboarding:** register in zaq before provisioning portal ([7908c35](https://github.com/www-zaq-ai/zaq/commit/7908c35a032e0f4d32d40caf5bdada3bf1a0b18d))

## [0.12.0](https://github.com/www-zaq-ai/zaq/compare/v0.11.0...v0.12.0) (2026-06-16)


### Features

* **accounts:** gate user portal provisioning behind explicit consent modal ([d1c5f6f](https://github.com/www-zaq-ai/zaq/commit/d1c5f6f4582eced542ac803d028a8817e96ec36f))
* **accounts:** provision ZAQ Provider credential on bootstrap onboarding ([870d9cf](https://github.com/www-zaq-ai/zaq/commit/870d9cf6f3d5efbb23fa1bdb5433a2208ac7734d))
* **agent:** add Apify MCP endpoint and fix Firecrawl remote URL ([caa4047](https://github.com/www-zaq-ai/zaq/commit/caa4047702f40d95d502302ea2d179e10b6eff91))
* **agent:** improve error classification with typed errors, budget exceeded message, and stream error suppression ([09d4f5e](https://github.com/www-zaq-ai/zaq/commit/09d4f5e09b7e0ed8fc9ff1ab547bd6fcf8bb4783))
* **agent:** refresh zaq router default model catalog with new llm, vision, and embedding models ([9b2b10c](https://github.com/www-zaq-ai/zaq/commit/9b2b10c74208d7fde862460c4e224242534b0fbe))
* **communication, AI agent:** stream llm response with full trace logging and live rendering ([b1efc03](https://github.com/www-zaq-ai/zaq/commit/b1efc03507ca26a7d4eb6b2b87f97e976412a33e))
* **live:** redirect to ingestion with persistent welcome flash on consent accept ([a5d085e](https://github.com/www-zaq-ai/zaq/commit/a5d085e4d3c42cacb405ca621896f034c5aed1c1))
* **live:** show spinner in save changes button during form submission ([3f21ea3](https://github.com/www-zaq-ai/zaq/commit/3f21ea361e14ede251beb091a590189537ac2944))
* **onboarding:** add portal liveness gate, dynamic consent copy, and zaq provider fallback ([13ca5a8](https://github.com/www-zaq-ai/zaq/commit/13ca5a8902fbb49cb86442954286e609f8a36426))
* **onboarding:** allow email override after 409 conflict in portal activation ([8c1ddec](https://github.com/www-zaq-ai/zaq/commit/8c1ddec346b802dacb8cc039f23c39dc22fe0599))
* **onboarding:** portal email sync, network payload, and scenario tests ([43d82fc](https://github.com/www-zaq-ai/zaq/commit/43d82fc12481ee5afab729109b2060cec844d21a))
* **onboarding:** pre-provision portal before account creation, add machine-conflict and email-override ([43c3424](https://github.com/www-zaq-ai/zaq/commit/43c3424cf4c5b5ca032c0e99847bfb78cd826b78))
* **onboarding:** replace machine_fingerprint with machine_signals payload and fix update_email arity ([23f0e05](https://github.com/www-zaq-ai/zaq/commit/23f0e05f62cffb1f9fd4fba478b51a14642be0a4))
* **system:** persist machine fingerprint to file for stable identity across restarts ([ad6b026](https://github.com/www-zaq-ai/zaq/commit/ad6b0269c35e5aa2f09ff27ef3d1c9d9c4ceb3ae))
* **web:** add icons to gear settings dropdown menu items ([4ac1aaa](https://github.com/www-zaq-ai/zaq/commit/4ac1aaaf35808846438bba7f487eb7a9a2c23c9c))


### Bug Fixes

* **agent:** default to openai/gpt-oss-120b and disable unavailable models ([945e279](https://github.com/www-zaq-ai/zaq/commit/945e27982aaa3fe1641d8dfe2294676c4181b324))
* **agent:** surface provider errors instead of empty bubbles and add title fallback ([2637d66](https://github.com/www-zaq-ai/zaq/commit/2637d66ed3b4e2a08f8d74a7d7d597d61afb7514))
* **AI agent:** correctly collect token usage measurements in messages and in dashboard telemetry ([5fa7373](https://github.com/www-zaq-ai/zaq/commit/5fa737338dbe35243f882347888ceeb69da7ab2f))
* **BO:** correctly assign trace field type in migration, remove storybook from coverage ([7eb1f40](https://github.com/www-zaq-ai/zaq/commit/7eb1f408ee609e0515f9e49b62ffd0dc76dab6dd))
* **live:** bypass req.test plug in e2e bootstrap to unblock dashboard moun ([3f57db8](https://github.com/www-zaq-ai/zaq/commit/3f57db815f42639af43a1b5ebd86b7fc04c82b8e))
* **live:** replace flash redirect with post-accept modal on portal consent ([339e648](https://github.com/www-zaq-ai/zaq/commit/339e648cd9d1bdac4e7a8979836592dcecb7d3d9))
* **live:** surface error outgoing to replace empty streaming bubble ([bb8d143](https://github.com/www-zaq-ai/zaq/commit/bb8d143e4ca51e254587625f6cf05d7249982a55))
* **onboarding:** add email to user consent popup ([71be075](https://github.com/www-zaq-ai/zaq/commit/71be07522d1bc2ea678c64ef4fc9a053ebf7762d))
* **onboarding:** atomic bootstrap provisioning via sage, nil endpoint default ([d10aa4e](https://github.com/www-zaq-ai/zaq/commit/d10aa4ec3948f71667535746fae4f8aef316d4fe))
* **onboarding:** load portal consent banner async and drop machine fingerprint ([fa12c70](https://github.com/www-zaq-ai/zaq/commit/fa12c70109aa9bffa639e641e92c638cb2a8aef7))
* **onboarding:** surface portal errors, dedupe requests, offline router ([83cc619](https://github.com/www-zaq-ai/zaq/commit/83cc619e0eda14ab921da9eebf91331fd8fa1348))
* **People:** no people creation for BO messages ([a611f83](https://github.com/www-zaq-ai/zaq/commit/a611f83be59e97164e57d1d8f9336d8dd8f5898c))
* **web:** restore tool_calls_popin component dropped in merge ([9ba1534](https://github.com/www-zaq-ai/zaq/commit/9ba15349cf2df2f2c63a8ea1ede6d5546fa86193))
* **web:** validate email format in portal consent modal ([623b489](https://github.com/www-zaq-ai/zaq/commit/623b489ccfc1c20d58dbbb4ee31cfa25b8971292))


### Refactoring

* (BO) design migration for the ingestion list view (table) and fixing grid doc in storybook ([e17c270](https://github.com/www-zaq-ai/zaq/commit/e17c2705ce6fd5b7bd6cd63badb52ff7a9246c23))
* (BO) design migration grid view - ingestion page ([39a2cbd](https://github.com/www-zaq-ai/zaq/commit/39a2cbda72b0232d69658aa5cf26db126002faf3))
* (BO) extract all components from Ingestion page ([4cc4416](https://github.com/www-zaq-ai/zaq/commit/4cc4416938c9b803872dc3cb6ef2f07ed49fd249))
* (BO) hiding button preview from grid in ingestion ([446959f](https://github.com/www-zaq-ai/zaq/commit/446959f25163324973ad3b02bc3c41da31c61cff))
* (BO) migrate design of component dropzone ([0498f39](https://github.com/www-zaq-ai/zaq/commit/0498f391e37ff489a6dfd199ed7e9f18523dadbe))
* (BO) Modal file preview UI migration - Ingestion ([db97064](https://github.com/www-zaq-ai/zaq/commit/db97064648a3d341b18ecfcccb7b04e6323a484a))
* (BO) status pill ui design migration ([21a1058](https://github.com/www-zaq-ai/zaq/commit/21a10585110aabbafaac4b1078e2886b571dc216))
* **accounts:** move portal provisioning into UserPortal.Onboarding boundary ([e1f5767](https://github.com/www-zaq-ai/zaq/commit/e1f5767b7b2e152aa8987cecd2557a05a40eaae2))
* **live:** extract portal consent lifecycle and zaq provisioner into dedicated modules ([ae5b876](https://github.com/www-zaq-ai/zaq/commit/ae5b876d8aba0597fc8cd6b7cae8931f69121122))
* **live:** move portal provisioning to dedicated module and decouple consent modal ([7e2f819](https://github.com/www-zaq-ai/zaq/commit/7e2f819b5157930f2f614c3385ecb049caf7294c))
* **onboarding:** centralize portal helpers and fetch metadata async ([dc6d7b3](https://github.com/www-zaq-ai/zaq/commit/dc6d7b33b5b248e162cd756a74bd01c67688db58))
* **onboarding:** unify blank?/1 helper and centralize portal client ([6d024aa](https://github.com/www-zaq-ai/zaq/commit/6d024aadfee59a4c79792f432aa7f1ce221a0a4d))
* **system:** send clear machine signals to portal without hashing ([3e207e0](https://github.com/www-zaq-ai/zaq/commit/3e207e0649f395b739b931a1a8d31972b1808ad4))

## [0.11.0](https://github.com/www-zaq-ai/zaq/compare/v0.10.0...v0.11.0) (2026-06-11)


### Features

* **bo-layout:** migrate sidebar styling to --zaq-* token system ([7ac2041](https://github.com/www-zaq-ai/zaq/commit/7ac2041e3301be821ed5702c1ca376b9ad7d5516))
* **design-system:** add gradient border to primary btn, shape tokens, and component styles layer ([82ef3b8](https://github.com/www-zaq-ai/zaq/commit/82ef3b8b00da63a9f2c992b62ebaedd582e69042))
* **design:** add zaq-text-* semantic text style classes from Figma ([f602b7b](https://github.com/www-zaq-ai/zaq/commit/f602b7b44b054b72e68b4262848e00812ac837fa))
* **ingestion:** add pluggable fts backend with native postgres default ([121fbb6](https://github.com/www-zaq-ai/zaq/commit/121fbb608c0d723bbc71b15e9fe8f81988d9f48e))
* **skills:** add /design-migrate skill for incremental styling migration ([126abfd](https://github.com/www-zaq-ai/zaq/commit/126abfde412e28fd7f9af4ba3bd98847a0927af1))
* **skills:** add file write restrictions to design-migrate skill ([7683824](https://github.com/www-zaq-ai/zaq/commit/7683824d6064ec88035d2280c58e5619332b273a))
* **skills:** add no-token-for-role annotation and forbidden example to diff format ([0943b63](https://github.com/www-zaq-ai/zaq/commit/0943b639aae0a305e7323d48400cb3eeff07b2e5))
* **skills:** add semantic token role-matching rule to design-migrate invariants ([8f3d7cf](https://github.com/www-zaq-ai/zaq/commit/8f3d7cfe6f23428486c271db3d74458c31395616))
* **skills:** add targeted e2e verification step to design-migrate skill ([8e9ec67](https://github.com/www-zaq-ai/zaq/commit/8e9ec67b2f89681b4abb371945ff64a4e49e888a))
* **storybook:** add button playground, semantic token rename, and btn.css ([631efd7](https://github.com/www-zaq-ai/zaq/commit/631efd7270ee61669a131ba54e9e23c12e4067d1))
* **storybook:** add component stories for BoModal, ChannelIcons, IconRegistry, MasterDetailLayout, and SearchableSelect ([58e5d7d](https://github.com/www-zaq-ai/zaq/commit/58e5d7db325a61cb2590757b0d36079dc45464b5))
* **storybook:** add foundations/palette story with raw CSS variable swatches ([2aba2dc](https://github.com/www-zaq-ai/zaq/commit/2aba2dcfb9fb6b3d3a9cdea880a27f42be8afac4))
* **storybook:** add foundations/spacing and foundations/typography stories ([06e5f8f](https://github.com/www-zaq-ai/zaq/commit/06e5f8f4f146be43a98689d2f56259686454be3e))
* **storybook:** add icon + icon-only button variations to playground ([8cffb5c](https://github.com/www-zaq-ai/zaq/commit/8cffb5ce69decea84880cd1b913c8bfb38f926aa))
* **storybook:** add line-height and letter-spacing token rows to fonts story ([31da8f6](https://github.com/www-zaq-ai/zaq/commit/31da8f610e4724c23a5a7f985373ca826db8f04a))
* **storybook:** add Text Styles page to Semantics using zaq-text-* classes ([d6cafaa](https://github.com/www-zaq-ai/zaq/commit/d6cafaab720c9c1254da50c2b128ce1506e51862))
* **storybook:** move colors/borders/shadows into new Semantic section ([0b0bc1e](https://github.com/www-zaq-ai/zaq/commit/0b0bc1e33365a04444cb21837a650d5829c3187a))
* **storybook:** reorganize stories into categorized sections with semantic tokens ([cc1fe1a](https://github.com/www-zaq-ai/zaq/commit/cc1fe1a843588674fffd7aac1173928f5e64bdc9))


### Bug Fixes

* **AI Agent:** increase Executor call to factory.await/2 timeout to match the config in factory module ([4befb57](https://github.com/www-zaq-ai/zaq/commit/4befb57fdc52facb6f66b7ab9cc0591481be238e))
* **CI:** storybooks e2e exclude from ci ([8b74e1a](https://github.com/www-zaq-ai/zaq/commit/8b74e1a903d558b61b999ec7f6a63c33c843d586))
* **communication channel,imap:** strengthen ssl management and harden flaky tests ([36bf63a](https://github.com/www-zaq-ai/zaq/commit/36bf63a571f828c22f62bbc0251d7ddaaedcb4fd))
* **config:** make dev.secret.exs import conditional to unblock CI ([2081ad9](https://github.com/www-zaq-ai/zaq/commit/2081ad961bc38438c7349bf1aa40e058981a7db3))
* **config:** make dev.secret.exs import conditional to unblock CI ([a64a8f9](https://github.com/www-zaq-ai/zaq/commit/a64a8f97cdd7222382eba99c50233913c1cfd773))
* **data source:** support jwt_bearer (service account) in auth credentials, implement for google drive ([1bd1c5a](https://github.com/www-zaq-ai/zaq/commit/1bd1c5a7d9ef068b0df0cc9aaac828055e513606))
* **e2e:** pin Storybook server to PORT=4000 MIX_ENV=dev to avoid port collision with test server ([a71aa73](https://github.com/www-zaq-ai/zaq/commit/a71aa732c445e13e61967c878f01a98fa4899a59))
* **foundations:** add unit to --letter-spacing-relaxed (1.0 → 0.1em) ([156f58c](https://github.com/www-zaq-ai/zaq/commit/156f58cc80feed42250097b48007e07aa037135e))
* **ingestion:** activate paradedb on fresh installs via probe-driven setup ([946f783](https://github.com/www-zaq-ai/zaq/commit/946f783448492a19c3524936b4f17b494a074209))
* **ingestion:** detect paradedb via functional probe and split fts ci ([8d76581](https://github.com/www-zaq-ai/zaq/commit/8d7658166baf4bf09abd6675f774c3f4300b9439))
* **ingestion:** keep paradedb detection from aborting open transactions ([234d246](https://github.com/www-zaq-ai/zaq/commit/234d246b69bcb622b97a73ac19c629f493a83522))
* **mcp:** enable context-awesome in MCP directory ([f8fde48](https://github.com/www-zaq-ai/zaq/commit/f8fde4863a30338fbbf585960954c4f5f075ae6a))
* **MCP:** enable firecrawl and tweetsave MCP now working with jido_mcp ([99ee44f](https://github.com/www-zaq-ai/zaq/commit/99ee44f648a192b67aaf605ebeb065cf892fe763))
* resolve merge conflict in config/dev.exs, apply storybook config changes ([5f3bf3d](https://github.com/www-zaq-ai/zaq/commit/5f3bf3dea2b536343f75393403d2477400eb27d9))
* restore configs ([edd5151](https://github.com/www-zaq-ai/zaq/commit/edd515118ed852993e6653ec33a3b774e243c88a))
* **skills:** add batching section to design-migrate skill ([eed021f](https://github.com/www-zaq-ai/zaq/commit/eed021ff5a224e11cf36d3418ac7c667c4a4d8a7))
* **skills:** add timing column to file write restrictions to prevent premature component edits ([c3c32f0](https://github.com/www-zaq-ai/zaq/commit/c3c32f0f68c28b85efa31e192d58c947e9e5d707))
* **skills:** address quality review findings in design-migrate skill ([b75f2d7](https://github.com/www-zaq-ai/zaq/commit/b75f2d70c3a066f1f4fdcd17cf120dd3198b9291))
* **skills:** convert design-migrate to directory structure (SKILL.md) ([08702e9](https://github.com/www-zaq-ai/zaq/commit/08702e9d4a723e873d12f5230a5109dc740a1d36))
* **skills:** replace 'app template' language with explicit file allowlist in Step 4/5 ([99cc6f4](https://github.com/www-zaq-ai/zaq/commit/99cc6f4e468c08e8760d39c6867544fca5a95020))
* storybook toggle switch dark mode ([a63fbce](https://github.com/www-zaq-ai/zaq/commit/a63fbce96ac282ca1e41d99e95488428552559b7))
* **storybook:** add missing surface-dark swatch to semantic colors story ([8b7758a](https://github.com/www-zaq-ai/zaq/commit/8b7758af18209912f5abefbf3183f1e4073e8227))
* **storybook:** convert index.exs to PhoenixStorybook.Index modules for correct sidebar ordering ([f9a7b9e](https://github.com/www-zaq-ai/zaq/commit/f9a7b9ec32202f5b0894606c5de81c4733a0f683))
* **storybook:** convert layouts index.exs to module format and set folder_index 4 ([27e3938](https://github.com/www-zaq-ai/zaq/commit/27e39382f988597eab1080222aea53a8e951a663))
* **storybook:** correct font token labels to --zaq- prefix ([4290762](https://github.com/www-zaq-ai/zaq/commit/42907622544e72f394e98dd46ed3fe6a734bfb10))
* **storybook:** escape HEEx {@ expressions in code display blocks ([948dd3b](https://github.com/www-zaq-ai/zaq/commit/948dd3bac90b1bc781de3788ec6d8e3a3919a7cf))
* **storybook:** fix 5 stories that failed the smoke test ([3487358](https://github.com/www-zaq-ai/zaq/commit/34873581e3247f06cc091843be1c7c523815dc9c))
* **storybook:** fix gitignore, reuseExistingServer CI safety, restore heroicons sparse, revert storybook version bump ([4403147](https://github.com/www-zaq-ai/zaq/commit/4403147d84ac7451aeaa150819cb266a02940af7))
* **storybook:** isolate ZAQ dark mode from DaisyUI via data-zaq-theme attribute ([4be4e0a](https://github.com/www-zaq-ai/zaq/commit/4be4e0a4e56598fcc1e2e5c83236580be618fd8c))
* **storybook:** pin Welcome to first position in sidebar via root .index.exs ([b2be326](https://github.com/www-zaq-ai/zaq/commit/b2be3266901141218d105c8a9eabcea24bd36ab0))
* **storybook:** poll for server readiness in globalSetup, commit story-urls sentinel ([299be81](https://github.com/www-zaq-ai/zaq/commit/299be813b85b6bbf676e0369dddb887210dbc0c4))
* **storybook:** prevent large scale bar overflow, update description ([94ef1e8](https://github.com/www-zaq-ai/zaq/commit/94ef1e8b581633f5f6a1efdd370b9b4be52d1dfc))
* **storybook:** rename index.exs to .index.exs so PhoenixStorybook detects folder index modules ([0944daa](https://github.com/www-zaq-ai/zaq/commit/0944daaa90fdabe3530d4dd8af3e8ff4ecdee017))
* **storybook:** replace .dark class shim with psb → data-theme dark mode bridge ([61744c7](https://github.com/www-zaq-ai/zaq/commit/61744c7a92806c2f5ed561c3a5902805b3725ec7))
* **storybook:** replace &lt;&gt; sigil sample in text_styles story to fix HEEx compile error ([6fed9f9](https://github.com/www-zaq-ai/zaq/commit/6fed9f9245e6004ee14e6081d46448fc0c0677c6))
* **storybook:** replace hero-plus/arrow-down-tray with icons already in Tailwind output ([1c0a744](https://github.com/www-zaq-ai/zaq/commit/1c0a74459518e049d8c76b9ad9fb8a6d29bdebfb))
* **storybook:** replace legacy --zaq-font-primary with --zaq-font-family-body in colors story ([306ea84](https://github.com/www-zaq-ai/zaq/commit/306ea84d2ffd006378e0b8988bf2b24e90a56294))
* **storybook:** update spacing story to --zaq-scale-* token names, add missing scale tokens ([c25312b](https://github.com/www-zaq-ai/zaq/commit/c25312b3e60b34ee4d801c0068acee81cecd35dc))
* **storybook:** use blue-400 for scale bars, fix overflow on large tokens ([1f8f427](https://github.com/www-zaq-ai/zaq/commit/1f8f42700d377adc02d8388807b0b58901da09f3))
* **storybook:** use filesystem discovery to find all stories, fix webServer url redirect ([2ef4f94](https://github.com/www-zaq-ai/zaq/commit/2ef4f940044557b4887a6877e3ed407ba613ebec))
* **storybook:** use globalSetup for story discovery to fix empty test registration ([2e3d673](https://github.com/www-zaq-ai/zaq/commit/2e3d673dc3617a5ff104894c1ed1a786b10e2276))
* **storybook:** wrap poll context in try/finally, skip final sleep on last attempt ([74de0e5](https://github.com/www-zaq-ai/zaq/commit/74de0e591538d97b50a791f2c2a0ebc8f49a6535))
* **tests:** eliminate port race in OpenAIStub and fix precommit failures ([eb2e799](https://github.com/www-zaq-ai/zaq/commit/eb2e799988141e29c1f3eb2d2b074e51b883c1db))


### Refactoring

* **auth credentials:** multiple config management per data source ([9ed4f31](https://github.com/www-zaq-ai/zaq/commit/9ed4f31a11993c1e2a603b24f34bd7e28307b9f7))
* **connect:** normalize scope parsing and document sync jwt refresh ([42473d4](https://github.com/www-zaq-ai/zaq/commit/42473d479a1541fccb2156d277862dd70600f19f))
* **css:** prefix all foundation and semantic tokens with --zaq- ([8fe0cd2](https://github.com/www-zaq-ai/zaq/commit/8fe0cd2fb6d1ee73f459a1f9a3b90fb4a4fca013))
* import dev.secret.exs at the end ([6e2f19f](https://github.com/www-zaq-ai/zaq/commit/6e2f19ffbcb7e21e5e490e2c23299f2dd4b294b4))
* **ingestion:** extract probe result helpers and bm25 query builder ([903e42a](https://github.com/www-zaq-ai/zaq/commit/903e42ae6e9edcf16750c2d30209c4490083fccc))
* split concerns to inject figma script on dev only ([edb88e7](https://github.com/www-zaq-ai/zaq/commit/edb88e79917e009993c316179ff9cc8d8be00e9f))
* **storybook:** consolidate e2e tests and move storybook to dev ([e203baf](https://github.com/www-zaq-ai/zaq/commit/e203baf63c781b7a2463d0ab7c722e46dade18bf))
* **storybook:** consolidate e2e tests and move storybook to dev ([62a08ee](https://github.com/www-zaq-ai/zaq/commit/62a08ee6101ca099c327a75651ed1c60cc9a6f6a))
* **storybook:** move core_components and chat_message stories to legacy_ui/ ([9ab10aa](https://github.com/www-zaq-ai/zaq/commit/9ab10aab95ab099f26da8a516d1e0a84b3e9f896))
* **storybook:** rename text_styles story to text_styles_deprecated ([402bdeb](https://github.com/www-zaq-ai/zaq/commit/402bdeb771be3f07287cd7f3d493e46bdb983748))
* **storybook:** strip raw palette sections from colors story ([d27072f](https://github.com/www-zaq-ai/zaq/commit/d27072f7967cb45f9adbacd0daf33b8d8390d228))

## [0.10.0](https://github.com/www-zaq-ai/zaq/compare/v0.9.0...v0.10.0) (2026-05-28)


### Features

* **BO:** Expose global base url field and use for oauth2 and webhooks ([bf4ba40](https://github.com/www-zaq-ai/zaq/commit/bf4ba409ee5635c45e112fc8e5160144ab583d5a))
* **Channels:** Automatic webhook ingress management ([4016dda](https://github.com/www-zaq-ai/zaq/commit/4016ddade429e8c7d396c78600aae81d988d7222))
* **Channels:** introduce a new upsert_message event with rules to abstract that away from internal ZAQ consumers ([ab000b9](https://github.com/www-zaq-ai/zaq/commit/ab000b9daa950367ab393e7570e8beee6df09c6a))
* **communication channels:** define a channel based formatter for outgoing messages rendering ([26f5625](https://github.com/www-zaq-ai/zaq/commit/26f5625a78e14c70358c3b194ad4ec1a346d6db5))
* **communication channels:** display an indicator for the ingress status of active channels ([80e7fe5](https://github.com/www-zaq-ai/zaq/commit/80e7fe5be63cc93d7f57403db0b18f8e9d9b5872))
* **communication channels:** Telegram (int ID) integration with editable message and tool call registration ([05bd3a3](https://github.com/www-zaq-ai/zaq/commit/05bd3a338cf6b633f733100d338758c6852233ab))
* **Communication:** standardize capabilities display across channel types ([95c7b10](https://github.com/www-zaq-ai/zaq/commit/95c7b105d15b8737e392f591ed8162f2ba6c4b35))
* **Communication:** start wiring up webhooks into communication channels ([51096d7](https://github.com/www-zaq-ai/zaq/commit/51096d7671b0867a72d8efd4b05ca21dbbce6d60))
* **Data Source:** adding Actions for data source interactions ([da8b7dc](https://github.com/www-zaq-ai/zaq/commit/da8b7dc227162f2e2d3807c76a2b6a6f8f1b5eb9))
* **Data Source:** wire capabilities implementation ([a9932ed](https://github.com/www-zaq-ai/zaq/commit/a9932edd3793d46056f61b85ad0e4607767dd7a5))
* **Data Source:** wire create and edit docs into new Actions ([72e9a25](https://github.com/www-zaq-ai/zaq/commit/72e9a259feb1cb37ef4d6ef63fd4da1e373c762c))
* **DataSource:** Integrate google sheets connector and merge into google_drive Data Source ([a37d122](https://github.com/www-zaq-ai/zaq/commit/a37d122a6fb0ffa6c27646935501548b59b89588))
* enable webhooks route in channels ([7186781](https://github.com/www-zaq-ai/zaq/commit/71867818183145681ad4a87bff9d74e238eb43c4))
* **engine:** add EventRegistry CRUD ops + Workflows sync + Event.new/3 compliance ([42e6aa8](https://github.com/www-zaq-ai/zaq/commit/42e6aa8da7eb87d24b6e59e3f4ab182939e11196))
* **engine:** TriggerNode threads event payload into workflow starting node input ([5597daf](https://github.com/www-zaq-ai/zaq/commit/5597daf9132f414bd57965328f45b9a981a84856))
* **workflow:** add contract to maintain on_success and on_failure path for the workflow ([b58a8da](https://github.com/www-zaq-ai/zaq/commit/b58a8daea80d499e9c553f5ce24c27185dae0842))
* **workflows:** add structured log storage to workflow step runs and email tools ([2b18822](https://github.com/www-zaq-ai/zaq/commit/2b18822e29f6782aea22796a5610a5d3b1375309))
* **workflows:** data model — zaq-3ux ([0583557](https://github.com/www-zaq-ai/zaq/commit/05835573b7a3501793ea22d189c9ea163693b50f))
* **workflows:** make workflows runnable from DB — zaq-3ux ([ba8226d](https://github.com/www-zaq-ai/zaq/commit/ba8226d571ef2fec9af1b438c9de2cd2643eb80d))
* **workflows:** move into engine namespace, rename ActionResult to StepRun, add structured logging with ([c8ad192](https://github.com/www-zaq-ai/zaq/commit/c8ad1925005ace4d190eee3434427d5f44c97148))
* **workflows:** replace raw steps map with typed StepNode/StepEdge embedded schemas ([bd243f4](https://github.com/www-zaq-ai/zaq/commit/bd243f42585dec104f4a75bc7fcb87f9d1e7b49c))
* **workflows:** replace trigger system with event-driven NodeRouter/PubSub architecture ([018a27d](https://github.com/www-zaq-ai/zaq/commit/018a27d6a2cd839c7a3319b9bc98f3fc7581d30c))
* **workflows:** wire DB-stored runs to Runic execution with ActionResult tracking, fix condition ([c6120d7](https://github.com/www-zaq-ai/zaq/commit/c6120d708f178eb332dbb6411af169a9edec0d75))


### Bug Fixes

* **agent:** max iterations ([b5187af](https://github.com/www-zaq-ai/zaq/commit/b5187aff3b833eafd924317025d2a5d900cccc5c))
* **agent:** stop using patch for max_iterations ([613302e](https://github.com/www-zaq-ai/zaq/commit/613302edd17be75946a6be4e0365c28d48e3ea4c))
* **bo:** add bulk delete for people with selection, confirmation modal, and gateway ([e79fbda](https://github.com/www-zaq-ai/zaq/commit/e79fbda6df9b7d02c6c76fc7be1e829054be8c4a))
* **bo:** address bulk-delete review findings — transactional delete, unified confirm bar, key normalization ([7e49cce](https://github.com/www-zaq-ai/zaq/commit/7e49cce3bdb49be594e1b7b9fd41e8b8f5ce575f))
* **Channels Config:** generalize Send message through NodeRouter ([f1ad3af](https://github.com/www-zaq-ai/zaq/commit/f1ad3af16a117739a6d00edce24a8539978e23ff))
* **communication channels:** deliver_outgoing :ok response handling ([e85ad16](https://github.com/www-zaq-ai/zaq/commit/e85ad1662c0eb9229054161f35bcfb4540c4538f))
* **Communication:** send_typing fix for non binary channel_id (i.e Telegram) ([f16a2b3](https://github.com/www-zaq-ai/zaq/commit/f16a2b3e2e635bd25693b4135743a5ac506ade58))
* **engine:** defer EventRegistry trigger load to handle_continue and make isolate_event_registry ([f0b28e8](https://github.com/www-zaq-ai/zaq/commit/f0b28e82ddfb620e0bd558b2d5258fb1a287b881))
* **engine:** EventRegistry.list_events/2 returns map instead of list ([f750415](https://github.com/www-zaq-ai/zaq/commit/f750415e4b9dce00ff73df9c5f28cb30fe4fd129))
* **test:** resolve module name collision and fix StepRun.statuses assertion ([ee2e4cc](https://github.com/www-zaq-ai/zaq/commit/ee2e4ccfdccbe90ede66907c5d1b6977035daf4e))
* **workflow:** creating and updating trigger sync the event registery ([298ce92](https://github.com/www-zaq-ai/zaq/commit/298ce9233e3e19ee990fc06fc1eb88d13a8dd66d))
* **workflow:** make event registry fire async and event name coupled with destination ([fa9b0ac](https://github.com/www-zaq-ai/zaq/commit/fa9b0acd16b6b3896b0bdb91362ba98078b7c9f9))
* **workflows/permissions:** address all PR review findings ([aadb282](https://github.com/www-zaq-ai/zaq/commit/aadb28288d5e2d834dc12f837b88a3827f0f6b92))
* **workflows:** auto-set started_at in create_action_result/3 ([c7431fa](https://github.com/www-zaq-ai/zaq/commit/c7431fac35052dcdfdda33ad23d1088f4f8c7204))


### Performance Improvements

* **channels:** only load ingress status indicator for active channels, allow deleting config with missing webhook ingress sub ([e49a0ac](https://github.com/www-zaq-ai/zaq/commit/e49a0acfe5928fde9a446c61fcd25302149079ee))
* **communication channels:** non blocking channel status load, non blocking formatting error ([8a38789](https://github.com/www-zaq-ai/zaq/commit/8a38789d3472454a436d0fa00f43eb1e46a924c2))


### Refactoring

* **Agents:** define an Error.format helper to use accross tools ([7eeadd6](https://github.com/www-zaq-ai/zaq/commit/7eeadd6e02ebebfba7cf21618634c9504d142820))
* **Agent:** Simplify data source tools code ([c094399](https://github.com/www-zaq-ai/zaq/commit/c0943992211850cf54c9da194da80c8d7a224fc7))
* **Channels:** adjust code path for code quality and upsert feature standardization ([2149b95](https://github.com/www-zaq-ai/zaq/commit/2149b95915106233644763b21d52bb207e7e29b1))
* **Channels:** Run webhook verification sync then enqueue Data Source webhook in Oban for async process ([df298b3](https://github.com/www-zaq-ai/zaq/commit/df298b382d249a6b62c3a305995ad58bbaef8d86))
* **Channels:** wire messages to new upsert_message feature ([2ba875e](https://github.com/www-zaq-ai/zaq/commit/2ba875ec364018a0dedb7b232f345bda408c0352))
* **data source:** resolve integration module in bridge ([76c2ed9](https://github.com/www-zaq-ai/zaq/commit/76c2ed9e2b61d65b9ca45ae765ccb93de490f50a))
* extract MapUtils, unify valid_rights contract, and add Action default callbacks via __using__ ([45edf8a](https://github.com/www-zaq-ai/zaq/commit/45edf8adedc65521192a423ffc2b77a956c9ea1d))
* Implement code review comments on channel's webhook ([49ffdde](https://github.com/www-zaq-ai/zaq/commit/49ffdde3fe9e956a6e3a843f3a4cbdea75fa4fc0))
* **NodeRouter:** deprecate call/ clauses ([c0a36dd](https://github.com/www-zaq-ai/zaq/commit/c0a36dd06250435b5ce8c49e99fc1a0af5bd1139))
* **permission:** move Ingestion.Permission to Permissions.DocumentPermission ([cf9219c](https://github.com/www-zaq-ai/zaq/commit/cf9219c511e83cc7ee1043fa60ce33ec436ea7a4))
* **System:** extract mcp, ai credentials and auth credentials into dedicated module files ([d39b28a](https://github.com/www-zaq-ai/zaq/commit/d39b28a77e63ba6ac2b051b858cdd750615ad6cd))
* **System:** extract remaining logic to keep routing only in system config live ([72e67ce](https://github.com/www-zaq-ai/zaq/commit/72e67ce797d806fd5548eaf4352ec64d663bdeea))
* **tools:** add output schema for tools for the workflow ([202fa9a](https://github.com/www-zaq-ai/zaq/commit/202fa9a6792b005ccaa8220e73e1a09200666bae))

## [0.9.0](https://github.com/www-zaq-ai/zaq/compare/v0.8.1...v0.9.0) (2026-05-15)


### Features

* **channels:** add datasource bridge and jido connect flow ([9908e95](https://github.com/www-zaq-ai/zaq/commit/9908e952e045606e7afedc3026a69e208e411653))
* **Data Source:** add data sources infrastructure and oAuth2 credentials support ([2843fea](https://github.com/www-zaq-ai/zaq/commit/2843fea50ca438131c71db2eb43c4e5e8773f47d))
* **Data Source:** request permissions with Records ([f11c3ab](https://github.com/www-zaq-ai/zaq/commit/f11c3ab59a2e0ef1b60055230753a7637ef171fd))
* **engine:** add :get_person engine api handler and update agent/pipeline dispatch to use it ([5407c88](https://github.com/www-zaq-ai/zaq/commit/5407c88821a1e7b88b2a0e7fbde42b524ebf9a2f))
* **system-config:** restore auth credential actions and rename tabs ([71c5799](https://github.com/www-zaq-ai/zaq/commit/71c5799d868927a9350c7cb9fe25855b53c5f864))


### Bug Fixes

* **agent:** enforce tool calls for listing queries, fix no-permission doc access, and hardcode answering ([056ffca](https://github.com/www-zaq-ai/zaq/commit/056ffca6b538a01b833974c55b723aa63e7015da))
* **agent:** replace list_knowledge_base_files with knowledge_base_overview, enforce tool_choice, fix ([36cc077](https://github.com/www-zaq-ai/zaq/commit/36cc07753f63a96aa65579ef8d402ffd476f8a58))
* **agents:** display stale tool keys with Removed badge and unblock editing ([abe8270](https://github.com/www-zaq-ai/zaq/commit/abe827042a79250b3194a2be719eecc7fe4b7826))
* **channel:** add incoming context to executor path ([dd64e32](https://github.com/www-zaq-ai/zaq/commit/dd64e3214186b32f6582df10a2bb830d07cd1049))
* forward telemetry dimensions through agent pipeline and increase ask timeout to 300s ([c8b958a](https://github.com/www-zaq-ai/zaq/commit/c8b958a029586f33fa178495f6531e10bc2c4082))
* **ingestion:** base ingested status on chunk existence instead of DB record presence ([68c4ff8](https://github.com/www-zaq-ai/zaq/commit/68c4ff8d319830f5a30c1bbd71860bafaec3dbde))
* **ingestion:** case-insensitive @ mention suggestions and rename regression tests (issue [#330](https://github.com/www-zaq-ai/zaq/issues/330)) ([0bdae1c](https://github.com/www-zaq-ai/zaq/commit/0bdae1cb28da36d264a84b7f0244b46904879667))
* **ingestion:** clean up orphaned document records when deleting a folder ([fb05282](https://github.com/www-zaq-ai/zaq/commit/fb05282de5ed1048f5efcfcf765630067ebae63a))
* **ingestion:** detect sidecar .md files by filesystem name matching instead of DB lookup ([a85b92d](https://github.com/www-zaq-ai/zaq/commit/a85b92df70f146cfb8a2bc65b9b0f0f52211563f))
* **ingestion:** handle legacy absolute-path sources in rename, delete, and upload tracking ([f64ad99](https://github.com/www-zaq-ai/zaq/commit/f64ad99b46bf55f9a1c533d6b77e6c3780bb875d))
* **ingestion:** include no-permission-rows docs as public by default in list_accessible_documents ([0617ae4](https://github.com/www-zaq-ai/zaq/commit/0617ae4a4a6efee23a81f0c4861ee9c2a421707a))
* **ingestion:** prevent track_upload from wiping ingested content on re-upload ([d92d29b](https://github.com/www-zaq-ai/zaq/commit/d92d29b0d53c935e57434e132d7d29eaa5091634))
* **ingestion:** rename tool and reject side car count ([43799da](https://github.com/www-zaq-ai/zaq/commit/43799da25c6deb446236fcc4fa5fad09a5462b85))


### Refactoring

* **BO:** split the system config tabs into specific components ([e4cd26f](https://github.com/www-zaq-ai/zaq/commit/e4cd26f61a6c7d9fa5dbf4050b787e3e4ef7716f))
* **channels:** align BO livechat with new Event passing logic, unify error management ([830fdbf](https://github.com/www-zaq-ai/zaq/commit/830fdbfc9bb622fb00a801463b570e0401f6452d))
* **channels:** node route dispatch chains multiple hops, leverage noderouter on Agents and Zaq -&gt; Channels node calls ([2635ed8](https://github.com/www-zaq-ai/zaq/commit/2635ed81663c3a48cef1dd1e0591b74e5bdee959))
* **channels:** restructure bridge behavior and split Zaq technical domains from communication domains ([a03ee66](https://github.com/www-zaq-ai/zaq/commit/a03ee661682485c2734866d30f6cb7eb374a4e43))
* **channels:** route channel delivery through API event boundary ([dba6162](https://github.com/www-zaq-ai/zaq/commit/dba61623d81fa8fd24b9b544d5886bc2afd42f80))
* **data source:** implement code changes to comply with code review ([a05bf13](https://github.com/www-zaq-ai/zaq/commit/a05bf13468f86a83629cdb4d2a72061ea3957049))
* **Endpoints:** enable channel specific routes ([40597f2](https://github.com/www-zaq-ai/zaq/commit/40597f234e2e38bd20d20249e768588df6dd9e6f))

## [0.8.1](https://github.com/www-zaq-ai/zaq/compare/v0.8.0...v0.8.1) (2026-05-08)


### Bug Fixes

* **agents:** cover it with e2e tests ([1bbcf84](https://github.com/www-zaq-ai/zaq/commit/1bbcf844f1b9b8a73efe19835df2adb71d769228))
* **agents:** fix OpenRouter case mismatch and add full E2E coverage ([8a22216](https://github.com/www-zaq-ai/zaq/commit/8a2221667fea94fbdbbd44b0b2231fb4ffef4a37))
* **agents:** scroll to flash/inline errors after DOM reflow using requestAnimationFrame ([4424f6e](https://github.com/www-zaq-ai/zaq/commit/4424f6e240a7756f6060e550448d4127485f1bef))
* **agents:** when error occurs on agent page it scrolls for user to know what's the error ([2f8e183](https://github.com/www-zaq-ai/zaq/commit/2f8e1832a8fd3187d11c06785712d4419f1df1b8))
* **chat:** add delete chat confirmation modal and new_chat event ([f748618](https://github.com/www-zaq-ai/zaq/commit/f748618f67c4d39f2a2a897c29216278a8976084))
* **chat:** delete chat button ([f0b0dc3](https://github.com/www-zaq-ai/zaq/commit/f0b0dc37a330370ed75a0ff13d8999abd4c726da))
* **chat:** rename clear-chat to new-chat button and fix e2e selector ([1f937fe](https://github.com/www-zaq-ai/zaq/commit/1f937fe52f403ebd119933b16637034921fa7fb6))
* **ci:** add a summary for the releases ([7762b3f](https://github.com/www-zaq-ai/zaq/commit/7762b3f1790877a53ff89e402ba62fd649df932b))
* **ci:** compile into _build/test-e2e to eliminate double Elixir compilation in E2E workflow ([2b1290f](https://github.com/www-zaq-ai/zaq/commit/2b1290f42a26904627e637940fdf3c6882e18097))
* **e2e:** stabilize remove-MCP test by waiting for modal close ([17a44e3](https://github.com/www-zaq-ai/zaq/commit/17a44e3209303ae93e58700606561fd502084b52))
* **ingestion:** allow cancelling processing jobs and stop pending chunk workers ([33f800c](https://github.com/www-zaq-ai/zaq/commit/33f800c70e7a6b5ad03946da54f9f9ae48c8917c))
* **ingestion:** atomic stop_job, race guard, friendly error messages, and embedding settings link ([88f68ae](https://github.com/www-zaq-ai/zaq/commit/88f68aea1a8e185e32f25c2d6e703771812f1a32))
* **ingestion:** cancel stuck jobs, stop chunk retries, and surface fatal errors to the user ([b5b39c5](https://github.com/www-zaq-ai/zaq/commit/b5b39c5614c0272337547f7eb2eacbf64bd043cf))
* **ingestion:** handle folder drops with batching, relative paths, and in-progress upload guard ([d68d554](https://github.com/www-zaq-ai/zaq/commit/d68d554875fc1b6e244cfea5a2514da7ff1362f3))
* **ingestion:** readEntries error handling, queue cleanup on destroy, skipped reset on upload, path tooltip, event doc ([a1da0d2](https://github.com/www-zaq-ai/zaq/commit/a1da0d23cdf32c4529150ef7e2f1aac5e1763772))
* **ingestion:** replace manual FS rollback with Sage saga and fix metadata fragment cast ([e914179](https://github.com/www-zaq-ai/zaq/commit/e9141794a6c9524dd8f699a2bd901d466f53f75a))
* **ingestion:** solid sanitize_bm25_query — fix Unicode whitespace and idempotency ([01e6f55](https://github.com/www-zaq-ai/zaq/commit/01e6f55f600c792d0e70b7713207a908c3cd38c8))
* **ingest:** update document sources and sidecar metadata when renaming a folder (issue [#331](https://github.com/www-zaq-ai/zaq/issues/331)) ([98a5456](https://github.com/www-zaq-ai/zaq/commit/98a5456195448f64f7f28a262ff9983abf7ea789))


### Refactoring

* **ingestion:** make directory rename DB updates atomic via Ecto.Multi ([6343212](https://github.com/www-zaq-ai/zaq/commit/6343212ff47e7eedf36b8b35202fec5841a5675f))

## [0.8.0](https://github.com/www-zaq-ai/zaq/compare/v0.7.3...v0.8.0) (2026-05-05)


### Features

* **agent:** enable custom AI agents declaration through the BO with chatting ability to a specific agent ([70ad5a8](https://github.com/www-zaq-ai/zaq/commit/70ad5a8f45b6fab2812c9cbb412449fd56f3d53f))
* **agent:** implement per-person Jido server spawning with unified routing across Pipeline and Executor ([e9c4413](https://github.com/www-zaq-ai/zaq/commit/e9c4413fe335eb18cf53f66d0e3b78dce706aea5))
* **agent:** replace on_status closure with Status.broadcast and gate PromptGuard in Api ([3918dc2](https://github.com/www-zaq-ai/zaq/commit/3918dc2bec0ab30b84110391f8c0bc02a5607d7f))
* **agent:** rewire agent pipeline with Status.broadcast, PromptGuard gating, and ChatLive ([7192eb7](https://github.com/www-zaq-ai/zaq/commit/7192eb7d3f1b043f0f9e9f864f744446d2f5fbcc))
* **agent:** scope server IDs by channel, add per-agent idle TTL, and inject history context on cold spawn ([2a13c05](https://github.com/www-zaq-ai/zaq/commit/2a13c0551cc76e74c91c366def3eacb649af0272))
* **agent:** scope servers per conversation and add per-agent idle TTL and memory context size config ([d9c4f86](https://github.com/www-zaq-ai/zaq/commit/d9c4f8634f4bace6b5431a2cc0d667a4cda3f2ac))
* **agents:** Make tools selection friendlier ([b623b8f](https://github.com/www-zaq-ai/zaq/commit/b623b8fd8e825d7a01807598530cfda8b5d28d41))
* **agent:** unify answering path through Executor as single execution boundary ([9c426d8](https://github.com/www-zaq-ai/zaq/commit/9c426d869472c6cb03a0ce84f8754b58cfb9cf41))
* **AI Agent:** Add MCP support to AI Agents with runtime configuration capabilities ([6d1d27e](https://github.com/www-zaq-ai/zaq/commit/6d1d27e819d5b749136d9520b3cd6fffe892cba4))
* **AI Agent:** implement draining strategy when stopping an Agent' server ([f61add4](https://github.com/www-zaq-ai/zaq/commit/f61add41188fcdfa13d5a0f8efe2c6e7e9e1e7d8))
* **AI Agents:** Wire communication channels to custom AI Agents ([51dac43](https://github.com/www-zaq-ai/zaq/commit/51dac43c1e4fc45bd3141eb55dcc7f74ac80355a))
* **AI agents:** wire more Jido.Action into AI Agents tools selection ([164adb4](https://github.com/www-zaq-ai/zaq/commit/164adb4200d18cc7ed4607f4728b40013eb3ecbb))
* **AI Agents:** Wire tool calling abilities into AI agents, wire logs from jido telemetry into console ([ccda430](https://github.com/www-zaq-ai/zaq/commit/ccda43064b6ecf5597ac1ba4c1cf2084d18c5336))
* **AI Agent:** wire tool calls to BO livechat and history conversations ([2154caa](https://github.com/www-zaq-ai/zaq/commit/2154caa0ecab74be64421c92a62177161248eb87))
* **answering:** provide a tool call to understand the file system ([b2d15b5](https://github.com/www-zaq-ai/zaq/commit/b2d15b5871d8d0a4e73b66a016c2be319368c0f3))
* **BO:** add update badge when a new Zaq release is available ([fb12db2](https://github.com/www-zaq-ai/zaq/commit/fb12db23fe8689d09f7018c24119a154d9796dad))
* **chat:** add content filter with [@mention](https://github.com/mention) autocomplete, folder scoping, and interactive file tokens ([4c1b0d6](https://github.com/www-zaq-ai/zaq/commit/4c1b0d692bbf67efa2dc11d5514e6775a1353647))
* **chat:** allow selecting a folder as a content filter from autocomplete ([fb96773](https://github.com/www-zaq-ai/zaq/commit/fb967736bef6c6e858811fcc91f6fc39459a02ed))
* display notice when trying to add MCP to agent with no active MCP available ([0b0e8c4](https://github.com/www-zaq-ai/zaq/commit/0b0e8c4c8f1631faa11ef79017c7b3c83f33188c))
* First connection doesn't require login anymore ([81f0494](https://github.com/www-zaq-ai/zaq/commit/81f0494671c19d7f01682bb7ab0154f52880fd00))
* implement simplified user onboarding at first login ([e853e59](https://github.com/www-zaq-ai/zaq/commit/e853e590534178b10e7324f8156c536fcb108d43))
* **ingestion:** add PPTX to Markdown conversion support ([dcf58a6](https://github.com/www-zaq-ai/zaq/commit/dcf58a6dbe55e58dbb0f7339997cbbe6eff301b1))
* **ingestion:** add PPTX upload support with PowerPoint icon ([4e471d0](https://github.com/www-zaq-ai/zaq/commit/4e471d094296e76ded86b4ac150aa2ca5413aa63))
* **MCP:** enable administration of MCPs with connectivity test ([a6cd73f](https://github.com/www-zaq-ai/zaq/commit/a6cd73f7bab7efd1ac29ebc97ad6958b3a0c4ed9))
* **MCP:** wire MCP to agent at runtime ([831ec45](https://github.com/www-zaq-ai/zaq/commit/831ec450f2decb051c51bfdb27bddf5b87112606))
* **readme:** add Discord badge ([06175f1](https://github.com/www-zaq-ai/zaq/commit/06175f1e6c60d93ca0db00d9a71774dbda8d2c3e))


### Bug Fixes

* **agent/channels:** update tests for async from_listener and derive_scope/2 refactor ([9ec10ff](https://github.com/www-zaq-ai/zaq/commit/9ec10ff696bf41e9b4f19081e7cd77d3eb93d501))
* **agent:** centralize pipeline error messages across channels and add error message tests ([4f3c5df](https://github.com/www-zaq-ai/zaq/commit/4f3c5df4b895c8a003a766ec681bb9c847892d8c))
* **agent:** handle history ([9787f99](https://github.com/www-zaq-ai/zaq/commit/9787f9921659dff5d51a40254c874018db530b5c))
* **agent:** harden permission model, remove silent nil bypass, and clean up LLM config ([276467b](https://github.com/www-zaq-ai/zaq/commit/276467b06a8120ecf06bdd7164c404a9f333bef3))
* **AI Agents:** properly surface agents mapping config to email mailboxes ([4b53827](https://github.com/www-zaq-ai/zaq/commit/4b5382724b5460696d92f0d8b32b70df85af141c))
* **AI Agent:** system prompt refresh logic ([d5727ea](https://github.com/www-zaq-ai/zaq/commit/d5727ea793cb871a6e7abb3366adb1d428f5e05e))
* **answering:** wire logprobs to confidence scoring and fix stream crash ([5e9e569](https://github.com/www-zaq-ai/zaq/commit/5e9e5695a3568d9b74cebdea8dde8e009c1255f8))
* **ci:** grant statuses:write to test job so Coveralls can post coverage status back to GitHub ([5924d4a](https://github.com/www-zaq-ai/zaq/commit/5924d4ae93e0f934a9fbd4f9d4dcef32065c6d3c))
* **filter-content:** address PR review findings — safe atom coercion, NodeRouter error logging, ConnectorRegistry tests, dotted-folder heuristic, and ingestion docs ([f813c72](https://github.com/www-zaq-ai/zaq/commit/f813c729af9f9d9c01df6af75ddf7fe459d183bf))
* **flash:** add auto-dismiss to BO flash with configurable duration and cover it with one e2e test ([13c8a5b](https://github.com/www-zaq-ai/zaq/commit/13c8a5b03d1b03e9ece2f39e66efda20b686c94e))
* **ingestion:** replace Task.async_stream :infinity timeouts with bounded defaults (90s chunks, 10s file stats) ([efb1823](https://github.com/www-zaq-ai/zaq/commit/efb1823af2898de463e3efd1f9483e9cdb09c8a8))
* **llm_db:** pre-create modality atoms before snapshot load to match LLMDB.Application boot contract ([195575c](https://github.com/www-zaq-ai/zaq/commit/195575ce93e822b25b65033ef591ab6e85ce5dc4))
* **llm-config:** remove json_mode and logprobs also enforce user to pick models have tools enabled based on llm_db ([b060fd5](https://github.com/www-zaq-ai/zaq/commit/b060fd5cc026d5d5ded5e42cc97877c720a5ed24))
* **local-installation:** update zaq-local ([ef762b5](https://github.com/www-zaq-ai/zaq/commit/ef762b54a0c0f72dab374dc9cc706cf3d3f09610))
* **mattermost:** restart listener on config changes ([ca06960](https://github.com/www-zaq-ai/zaq/commit/ca06960435ee2a1c2ea5c6021f6589f512126b52))
* **MCP:** one client_info name per mcp endpoint to avoid collisions, hide incompatible predefined MCPs for now ([16048f2](https://github.com/www-zaq-ai/zaq/commit/16048f29bcc7353e4db4862d3698d28a727d56c1))
* **quality:** add git_hooks and mix quality ([5bd2330](https://github.com/www-zaq-ai/zaq/commit/5bd23302f8e2c4289277dc717fea99173bea4a78))
* reconnect metrics to dashboard ([9a91ea6](https://github.com/www-zaq-ai/zaq/commit/9a91ea6864d5f6f030864254d59fe181e4272fbb))
* **release:** fix llm_db dep ([5eb4a36](https://github.com/www-zaq-ai/zaq/commit/5eb4a36489d00fb2e4ce2f289de6c811e0d708b1))
* **retrieval:** disable json mode when conversation history is present ([cbe974a](https://github.com/www-zaq-ai/zaq/commit/cbe974ac0b4052cee289a147a385419d27ad6c2f))
* **retrieval:** remove prompt template and make it hardcoded ([e381251](https://github.com/www-zaq-ai/zaq/commit/e38125142c150a07bb7cc7b26db8c5b0ae0b736b))
* **retrieval:** replace JSON-mode output with markdown parsing in retrieval agent ([d698b21](https://github.com/www-zaq-ai/zaq/commit/d698b21afba750cc9494e750cf8c189f849dd527))
* **source-filtering:** enhance the search filter with js functionality ([1abc960](https://github.com/www-zaq-ai/zaq/commit/1abc9602592eec6cac736f9e8db80a9f1487e2e8))
* support async EventHop types in NodeRouter.dispatch/2 ([a649325](https://github.com/www-zaq-ai/zaq/commit/a649325dda2c6efcb8cb40d69bc6a7850f3615c7))
* **telemetry:** trunc dimension label to avoid overflow ([44b39e9](https://github.com/www-zaq-ai/zaq/commit/44b39e9632c3abb6d20d7dd2f9b27d3eb581894c))


### Refactoring

* adjust code to avoid crashes from the new badge component ([dfca395](https://github.com/www-zaq-ai/zaq/commit/dfca39508b4783749e32e92034bbaa1daba995d9))
* **agent:** centralise all provider/spec/opts logic into ProviderSpec ([98d36d9](https://github.com/www-zaq-ai/zaq/commit/98d36d9000c1b653dc96e04dc18b935fb6ee82bb))
* **agent:** clean server manager and executor from history context and move it to factory ([11cf36a](https://github.com/www-zaq-ai/zaq/commit/11cf36aea3705a6e5226bc1289a653890d22c43b))
* **agent:** consolidate LLM/AnsweringAgent into Factory and fix e2e LLM tab isolation race ([8e1fdcf](https://github.com/www-zaq-ai/zaq/commit/8e1fdcf752f0c49d357ec80c689b8a79b2ad89ad))
* **agent:** extract provider/URL logic from Factory into ProviderSpec ([8b33dc2](https://github.com/www-zaq-ai/zaq/commit/8b33dc2f0497039c7f5cae74a149b79a1dc2e771))
* **agent:** migrate answering and retrieval to Jido AI agent with ReAct tools via ReqLLM ([ffe6149](https://github.com/www-zaq-ai/zaq/commit/ffe614998436066b56f20b1adfe7445b5c683f02))
* **agent:** move answering_configured_agent into Answering and unify generation_opts in Factory runtime_config ([cfbf570](https://github.com/www-zaq-ai/zaq/commit/cfbf570582d5e59a096d81cac8f1b76e06897f36))
* **agent:** move history loading out of ServerManager into Executor, with HistoryLoader owning routing ([facd1ef](https://github.com/www-zaq-ai/zaq/commit/facd1effbb867993f7160a1e9a79dd43d94979bb))
* **agent:** move provider/URL logic to Factory, remove last_active state, align pipeline answering with Outgoing ([d8bf39f](https://github.com/www-zaq-ai/zaq/commit/d8bf39f4adc88988babcd5658f5ca932df669e51))
* **agent:** remove AgentController, its routes, and dead prompt-guard output check from pipeline ([b3c156a](https://github.com/www-zaq-ai/zaq/commit/b3c156a0ba63462d3c6373c6b75c0a124fdb7b84))
* **agent:** replace hardcoded provider lists with llm_db lookups, consolidate fixed_url to Factory, ([471d42e](https://github.com/www-zaq-ai/zaq/commit/471d42edce368f08d29cddaa312472b1a72689ba))
* **agent:** replace LangChain/LLMRunner with ReqLLM across all agent modules ([d2eed0d](https://github.com/www-zaq-ai/zaq/commit/d2eed0d2e84e3262509cf63113976537e366ae4f))
* **AI Agent:** Cleanup the contracts for Agents &lt;-&gt; Process in ServerManager ([a88eaa8](https://github.com/www-zaq-ai/zaq/commit/a88eaa84edfb3e3cd4efffd87b2a6186aca334a4))
* **AI Agents:** Properly wire Agent server hot patch/shutdown strategy when config values change, harden new history loading selection extraction. ([f7ee723](https://github.com/www-zaq-ai/zaq/commit/f7ee7231104710c02b70c4b654b07c579b12f1dc))
* **AI Agents:** Provide system prompt from config at ask, wire telemetry ([4af2f79](https://github.com/www-zaq-ai/zaq/commit/4af2f79120a854d6136242705bf617ef40799fd5))
* align custom server_id and mcp management, eliminate duplicates ([75e1c2e](https://github.com/www-zaq-ai/zaq/commit/75e1c2ec2eb6344118b88a7b6524fbf177d9a03e))
* **answering:** conversation_enabaled true so communication channel can use answering agent. ([20cea28](https://github.com/www-zaq-ai/zaq/commit/20cea2869e40ffe2d4c2b44e8e372e1a4ea01007))
* avoid risk of orphaned agent processes, fix test flakiness in local test db ([b099f50](https://github.com/www-zaq-ai/zaq/commit/b099f50dd1ff1fd1bba6ad0139ab4e6b18d8927e))
* **BO:** stop duplicate DB calls on AI agents interactions ([6fbc219](https://github.com/www-zaq-ai/zaq/commit/6fbc219befb1735f61a261a126461f9b369297d7))
* bump jido_ai deps and align agent selection in channels ([bd9cd09](https://github.com/www-zaq-ai/zaq/commit/bd9cd0997bb62757a5cbd415c23891dc4288a00f))
* code format fix ([8c79b95](https://github.com/www-zaq-ai/zaq/commit/8c79b95f82483785506bc8975e2ec66dbc4f4366))
* code organization ([10ba1d8](https://github.com/www-zaq-ai/zaq/commit/10ba1d8e42bcb4c67d832c41c0dc80fa5bcfb091))
* correctly wire ctx in jido telemetry event to broadcast to BO, define clean BO chat ui update events with tool calls ([b90af31](https://github.com/www-zaq-ai/zaq/commit/b90af310bc7a3f3cc3bc1246087f020c21ab0604))
* **e2e:** replace fake NodeRouter with LLMRunner injection to fake only the LLM boundary ([558af04](https://github.com/www-zaq-ai/zaq/commit/558af0473ce3f2bb2f8e3cb6dd7dba7761cf4358))
* extract duplicate function in helper ([ae38a79](https://github.com/www-zaq-ai/zaq/commit/ae38a79a7588d47e5a28d285b84032510130130e))
* fix code duplication and slop ([d9654a5](https://github.com/www-zaq-ai/zaq/commit/d9654a586ba1e5e92a8cb2d724234af6aee37a70))
* fold Jido telemetry handlers into central bridge module ([f7bce06](https://github.com/www-zaq-ai/zaq/commit/f7bce06dd51e097f55cc1e66998ef099969b8ccb))
* implement pr review changes ([11ea528](https://github.com/www-zaq-ai/zaq/commit/11ea528f44e1f126419dff0be22c484a81775a21))
* include some seams to increase code coverage ([ac6efa5](https://github.com/www-zaq-ai/zaq/commit/ac6efa539c38b0a154500dcdc0723d4510e520ce))
* **mix:** remove ex_dna not needed in mix q ([8a09c59](https://github.com/www-zaq-ai/zaq/commit/8a09c596c1dc21eab70e3028e3f21485f0701cd2))
* reduce code duplication ([2c66105](https://github.com/www-zaq-ai/zaq/commit/2c661055378bf9818f8ec9747a37f3968ae59281))
* remove code duplicates and optimize code performance ([0a2684a](https://github.com/www-zaq-ai/zaq/commit/0a2684aa349f49e3da64c2a6a4c2c93b692e2008))
* remove dead code and avoid agent's process recreation on prompt updates ([c163584](https://github.com/www-zaq-ai/zaq/commit/c163584e845dceb571dc34745a7b8675460e167e))
* remove incoming concerns from server_manager, get history from Factory ([f3f8158](https://github.com/www-zaq-ai/zaq/commit/f3f8158aa202d95eb2f7ca99df3b338f7d21aa22))
* **UI:** move revealable secret field into a re-usable UI component ([8517cb9](https://github.com/www-zaq-ai/zaq/commit/8517cb93c298daeeb91324ed086f6e1d1efc30bc))
* update sorting logic and add docs ([a55b272](https://github.com/www-zaq-ai/zaq/commit/a55b2720ed1799c6701ae370846cc509b89e47bd))

## [0.7.3](https://github.com/www-zaq-ai/zaq/compare/v0.7.2...v0.7.3) (2026-04-21)


### Bug Fixes

* **chat:** add date separators to message list, conversation detail, and chat sidebar ([4136a0f](https://github.com/www-zaq-ai/zaq/commit/4136a0f68109aa6e8f4ad144cbba995d8b99dcd3))
* **chat:** persist welcome message in conversation history so loaded chats keep the original date ([08f8aa4](https://github.com/www-zaq-ai/zaq/commit/08f8aa4a4bb40166b3ff05eff9286a1d3cb47d33))
* **e2e:** alias nested E2E modules and fix alias ordering in Reset ([0b04ec7](https://github.com/www-zaq-ai/zaq/commit/0b04ec7a4602e57bd0e15eb221924c6514de6880))
* **e2e:** stabilize Playwright suite with /e2e/reset endpoint, LiveView settle waits, and server-side mtime touch ([d14f203](https://github.com/www-zaq-ai/zaq/commit/d14f2033acc3b1be31d1a7bf94fb22a148b54783))
* **ingestion:** deduplicate uploaded filenames using OS-style (n) suffix ([1dbd323](https://github.com/www-zaq-ai/zaq/commit/1dbd3238f4d503bd79edebbb6ade2e0cb1cddbdc))
* **ingestion:** restore overwrite behaviour for raw saves; add save_file/3, tests, and e2e dedup upload ([fc42061](https://github.com/www-zaq-ai/zaq/commit/fc420614982e6bb2c6499781bf23f84daa2fcc88))
* **ingestion:** skip language filter for simple-fallback BM25 queries to prevent missed results ([6c64763](https://github.com/www-zaq-ai/zaq/commit/6c64763a17ec02b19b140d99f3b1ead2aae3c401))
* **migration:** auto-migrate pgvector → paradedb in zaq-local.sh with full data preservation ([39ef775](https://github.com/www-zaq-ai/zaq/commit/39ef7751da7f0b382978765b701dc2a5569a4761))
* **telemetry:** anchor dashboard_data test timestamps to midday to prevent midnight boundary flake ([2707cf8](https://github.com/www-zaq-ai/zaq/commit/2707cf846d012ca450e57b67960f14c2d9ce1e77))

## [0.7.2](https://github.com/www-zaq-ai/zaq/compare/v0.7.1...v0.7.2) (2026-04-17)


### Bug Fixes

* **assets:** fix ontology_tree hook ([a501646](https://github.com/www-zaq-ai/zaq/commit/a501646c4dc04a3d58609c220472fc67f87de2ab))
* **bo-metrics:** add negative feedback charts and reorder layout ([d38ad1d](https://github.com/www-zaq-ai/zaq/commit/d38ad1df1923f7d97102137087fcad0803cd161d))
* **credentials:** complete migration from old providers config, enable safe deletion of credentials ([1d7d3f7](https://github.com/www-zaq-ai/zaq/commit/1d7d3f7ad9991328e19eb39ee316231808d6a8df))
* **ingestion:** add coverage for noeol reassembly, log_line prefix routing, and default args ([eda1277](https://github.com/www-zaq-ai/zaq/commit/eda127733e6f516a4fe03870f0d6454a6f55c661))
* **ingestion:** add regression guard for strip_local_image_refs stripping /tmp paths from markdown ([3a22c52](https://github.com/www-zaq-ai/zaq/commit/3a22c52e0898368386b94931c7c9fa7c08473cc2))
* **ingestion:** pass endpoint and model opts from system config into image-to-text pipeline ([5f9dc4f](https://github.com/www-zaq-ai/zaq/commit/5f9dc4fd7d38839ddc5294dfe2e32c167a1071cc))
* **ingestion:** replace stale System.cmd helper with Port-based tests covering exit codes, args, ([98e6684](https://github.com/www-zaq-ai/zaq/commit/98e6684107ab7b26fac4f5182762dbad009d175f))
* **ingestion:** rescue ErlangError from Port.open when python executable is missing in CI ([184a038](https://github.com/www-zaq-ai/zaq/commit/184a038ca32a741026e56fa2da690cf965bbba89))
* **ingestion:** strip local image refs from markdown before deleting tmp images ([9d905bf](https://github.com/www-zaq-ai/zaq/commit/9d905bfb93dd5dda5227b7ac83a1037d98d37193))
* **ingestion:** switch Port.open options to correct atom/tuple syntax for stderr_to_stdout and args ([e1495c0](https://github.com/www-zaq-ai/zaq/commit/e1495c043e10afa20572468fa25a1703ddace1fd))
* **ingestion:** use tmp dir for pipeline images and fix preview colspan ([3b0df61](https://github.com/www-zaq-ai/zaq/commit/3b0df61c4a6646b92706057ff297a6f8d6d9ed83))
* **logprobs:** adjust logprobs extraction on newest langchain deps ([e09d21e](https://github.com/www-zaq-ai/zaq/commit/e09d21e16d3119ec7a824bbc34635d6253f71d15))
* **pipeline:** restore :question key in answer_opts so Answering.ask receives the current user message ([b383560](https://github.com/www-zaq-ai/zaq/commit/b383560ddb42b5e2780a5d447384cbf2287f6458))
* **telemetry:** align cursor docs and centralize feedback reasons ([a9a15b8](https://github.com/www-zaq-ai/zaq/commit/a9a15b8b76af21b818baf937a10733f0eaa6d3da))
* **telemetry:** process rollups by point cursor ([d8209f1](https://github.com/www-zaq-ai/zaq/commit/d8209f1f84c43d1c1c1c4767c56be0220f86a233))
* **telemetry:** rebuild feedback metrics by message time ([09584fb](https://github.com/www-zaq-ai/zaq/commit/09584fbb0acb17c1bf1893d35b7f35d8694ca079))
* **telemetry:** repair qa message/no-answer parity and rollup rebuild ([6cab13c](https://github.com/www-zaq-ai/zaq/commit/6cab13c8efa13105802be4391202e2a8ca91249c))
* **ui:** remove overflow-hidden from image-to-text panel, round top corners on header ([82cf85a](https://github.com/www-zaq-ai/zaq/commit/82cf85a046ab78cedcd57966d05fb4b5d45b24d3))

## [0.7.1](https://github.com/www-zaq-ai/zaq/compare/v0.7.0...v0.7.1) (2026-04-11)


### Bug Fixes

* **conversation:** Send typing event to Channels router when retrieval pipeline is activated ([d6dac82](https://github.com/www-zaq-ai/zaq/commit/d6dac820b6898452817d66788c762a9fa5176732))

## [0.7.0](https://github.com/www-zaq-ai/zaq/compare/v0.6.4...v0.7.0) (2026-04-10)


### Features

* **bo:** add conversation history page with person/sender resolution and backfill ([d09ce21](https://github.com/www-zaq-ai/zaq/commit/d09ce217af24931d0214a746611156ba87242d2c))
* **channels:** delete all custom Mattermost code and redirect references to jido_chat_mattermost ([5cb4a4b](https://github.com/www-zaq-ai/zaq/commit/5cb4a4b2c6c754dab95db8bab1f325110073ebb4))
* **channels:** delete Router and remove dispatch_question path ([835f228](https://github.com/www-zaq-ai/zaq/commit/835f22882bfec7c1a9f0372dad8a2a3c79a40dd5))
* **channels:** introduce ChatBridge, ChatBridgeServer, and Conversations.persist_from_incoming ([ec0a9c6](https://github.com/www-zaq-ai/zaq/commit/ec0a9c607a1da5736c453cda75fb6fb00ced53a6))
* **channels:** move SMTP config into channel settings ([800e5e7](https://github.com/www-zaq-ai/zaq/commit/800e5e7c12d1306171afb48398be95a6d97e5c3c))
* **channels:** wire ChatBridgeServer into Channels.Supervisor with DB-driven adapter loading ([11528f5](https://github.com/www-zaq-ai/zaq/commit/11528f514aae2117dcb0b5dd2930bd9ccd6b394e))
* **chat:** Support mardown content from LLM, Support line level source references ([ba1d270](https://github.com/www-zaq-ai/zaq/commit/ba1d270bac61e8a20cee9e01686fe7565bb4228b))
* **chunk:** dispatch :after_embedding_reset hook from reset_table/1 ([8f3312d](https://github.com/www-zaq-ai/zaq/commit/8f3312df5ab0daf68dde63c35c4fe4e466d468c5))
* **communication:** add incoming email through IMAP configuration form and wire it to the channel's supervisor ([9e55700](https://github.com/www-zaq-ai/zaq/commit/9e5570033e7b8d5b4192b345996f4db0d771c35b))
* **communication:** IMAP email receiver architecture ([0cc71d7](https://github.com/www-zaq-ai/zaq/commit/0cc71d7bf6414b12e9df2eb4c227b89ed6e596d2))
* define Zaq.Engine.Messages.Incoming as canonical internal message struct ([807e612](https://github.com/www-zaq-ai/zaq/commit/807e6124ab474c874d27dabb7fdf9e19e397d0d8))
* **deps:** add jido_chat and jido_chat_mattermost dependencies ([446d44b](https://github.com/www-zaq-ai/zaq/commit/446d44b794cbdc184fee6e88bb9393bd6a453d5a))
* **e2e:** add observability endpoints for agent validation ([7d6ae94](https://github.com/www-zaq-ai/zaq/commit/7d6ae94c2e1763a4bcab31dbed820482fe2af5d4))
* **email:** add the implementation for an email:imap adapter to receive emails ([a2ea511](https://github.com/www-zaq-ai/zaq/commit/a2ea511b2f92cdacce20b1d71ab2f6c0a311e3b6))
* **file:** Move preview as in-place popin instead of separate tab ([f43482a](https://github.com/www-zaq-ai/zaq/commit/f43482a467be661a61072015066c28bb9656377b))
* **ingestion:** public tag UI — access column, share modal toggle, grid/list view polish, job filters, sticky header ([7895c2c](https://github.com/www-zaq-ai/zaq/commit/7895c2c420228d1d55ac27266a23d970677e7af7))
* **license:** remove slack/email/rag/multi-tenant features and add knowledge update and document update ([378f11a](https://github.com/www-zaq-ai/zaq/commit/378f11abed5625bf74cd8c59fe0d69d142dc209f))
* **llm:** add Anthropic provider support alongside OpenAI ([dce864b](https://github.com/www-zaq-ai/zaq/commit/dce864bf919e338e36206069f0f5c964ea22548a))
* **people:** add teams with searchable multi-assign and badge removal ([b93fedc](https://github.com/www-zaq-ai/zaq/commit/b93fedcc26e32e57c32a7406a3808f0f7655f5ef))
* **people:** identity resolution, team management, merge with team union, and e2e coverage ([eb20582](https://github.com/www-zaq-ai/zaq/commit/eb2058208f0ea46138e36709bc756ec7d4f8064e))
* **people:** port People CRUD from license_manager into zaq OSS ([cbe0fc9](https://github.com/www-zaq-ai/zaq/commit/cbe0fc993fc93625cf418e6d56d670781a580400))
* **pipeline:** include retrieved chunks in :after_pipeline_complete hook payload ([82691e1](https://github.com/www-zaq-ai/zaq/commit/82691e129e87433d5b9ec2d318de67863ad3f2b5))
* **rbac:** Person/Team Document Permissions ([26a2df6](https://github.com/www-zaq-ai/zaq/commit/26a2df6137580d4d751a25db25a398d7e0235f29))
* **title_generator:** add Anthropic provider support ([169daf0](https://github.com/www-zaq-ai/zaq/commit/169daf0ae11a54333dc3564d05972607eafe4072))


### Bug Fixes

* **agent:** normalize LLM chain errors across shared runner ([5e74904](https://github.com/www-zaq-ai/zaq/commit/5e74904ce2b8fc18dc20b31601cfd272ec0be12b))
* **channels:** safe map access for is_dm and add open_dm_channel to identity plug stubs ([6e08ee9](https://github.com/www-zaq-ai/zaq/commit/6e08ee9b9a137a62b1915bf57afb6eaf665bc9e8))
* **channels:** scope nostrum to dev/prod, drop adapter compat shim, and fix Credo nesting in register_handlers ([d571e33](https://github.com/www-zaq-ai/zaq/commit/d571e33976f47cbb6566e485bdd0814e00642152))
* **chat:** use requestSubmit() for form submission ([8566380](https://github.com/www-zaq-ai/zaq/commit/8566380be45004e81720593b44b2af9b41bc640d))
* **confidence:** graceful degradation if logprobs are not returned ([91caf25](https://github.com/www-zaq-ai/zaq/commit/91caf253a6ed3141b495a1f76459166d0639d898))
* credo and code review fixes for race, docs and memory leaks ([782804a](https://github.com/www-zaq-ai/zaq/commit/782804a2f9266447659da22620916d2d3409c66e))
* **credo:** resolve all ex_slop strict credo issues — rescue swallowing, identity cases, [@doc](https://github.com/doc) false on public fns, narrator docs, and obvious comments ([773ee4b](https://github.com/www-zaq-ai/zaq/commit/773ee4bacdeb104a4ec01df481fd24f885f5c90f))
* **discord:** wire Discord bridge — fix module loading, integer IDs, mention detection, and Nostrum test isolation ([0ae7a1d](https://github.com/www-zaq-ai/zaq/commit/0ae7a1d42d4a0397caeb948d4d3ab5a5663ce110))
* **docs:** resolve mix docs warnings for hidden modules, undefined refs, and missing Point.t() type ([bd56578](https://github.com/www-zaq-ai/zaq/commit/bd5657866cdce99c97bc197def17a72a395e7ce0))
* **document_chunker:** enforce token limits with title overhead, fix deep bold/italic/bold-numbered heading regex, ([9092b5a](https://github.com/www-zaq-ai/zaq/commit/9092b5ae327da60ee0f33d638dbf84dd8d1b144a))
* **e2e:** e2e tests adapted to new token based styles ([5fb79e0](https://github.com/www-zaq-ai/zaq/commit/5fb79e0dbcfc98e28cfee5072c18b9fe51eb1fa1))
* **e2e:** isolate build artifacts for E2E compile config ([f8dcf49](https://github.com/www-zaq-ai/zaq/commit/f8dcf4952efc8626aea52c5f9766cc5a6194dcb5))
* **email:** Incoming to Pipeline to Outgoing flow as proper reply in mailclient with live config refresh ([8dba950](https://github.com/www-zaq-ai/zaq/commit/8dba95049599a8d149892613f0da3e5858deefe5))
* **encprytion:** enforce a unique code path to handle strict encryption with clean UI errors ([b473ce4](https://github.com/www-zaq-ai/zaq/commit/b473ce476e67ace7312df80ff683166772241058))
* **ingestion, docs:** migration for ingest chunk jobs, moduledoc to new ingest chunk worker ([9461bbf](https://github.com/www-zaq-ai/zaq/commit/9461bbfc58e4fe9e2645a37ed6f00bcaf0cdc819))
* **ingestion, retrieval:** hybrid search limit, better error handling and additional tests ([4a58592](https://github.com/www-zaq-ai/zaq/commit/4a58592e072bf293116c739a0c8e8730ef218bd0))
* **ingestion,ui:** use source prefix conditions for folder visibility and add dismiss buttons, image icon, and ([44556bc](https://github.com/www-zaq-ai/zaq/commit/44556bccda9bd1fc3f0616b1035273189f61eac5))
* **ingestion:** dedicated queue for chunks embedding and ingestion ([5ac68f1](https://github.com/www-zaq-ai/zaq/commit/5ac68f15ba0a0cf677ca9c7cd6eb9712b993103c))
* **ingestion:** document processor compatible with atom and string keys ([05071ec](https://github.com/www-zaq-ai/zaq/commit/05071ec1cdb7a5716a13c48b45162b89b57f30a0))
* **ingestion:** fix visibility on smaller laptop screen size ([918ad0d](https://github.com/www-zaq-ai/zaq/commit/918ad0d97e2f8b9b2a6d02bf139331f3551765bd))
* **ingestion:** keep inline ingestion synchronous ([4e09669](https://github.com/www-zaq-ai/zaq/commit/4e0966965097114b1ab1270bfbb72a0fa6923fe3))
* **ingestion:** resolve multiple file bugs — sidecar visibility, jpeg support, upload errors/removal, accented ([e0d7f81](https://github.com/www-zaq-ai/zaq/commit/e0d7f816417843d517fc0743ac43b6ffa9da805f))
* **jido_chat:** zaq check the dm channel and set it up correctly in the person channel field ([051da6d](https://github.com/www-zaq-ai/zaq/commit/051da6de593b95c5c33ab70546f30b3663ddb16a))
* **notifications:** switch email delivery platform to email:smtp ([04c78a9](https://github.com/www-zaq-ai/zaq/commit/04c78a92156d0345ea1de8ed56bb029722db26cc))
* **people:** add people and add channel forms fixed ([f218f75](https://github.com/www-zaq-ai/zaq/commit/f218f7554c710a71f646cf3f3a93bb02e87a46ad))
* **people:** canonicalize email:imap platform and auto-link email channel on person find-or-create ([fd34818](https://github.com/www-zaq-ai/zaq/commit/fd348188ddfcb511cbe746e67cb67aa8ba3488d1))
* **people:** centralize email channel auto-linking and prefer real names over email-seeded ones ([e208f2e](https://github.com/www-zaq-ai/zaq/commit/e208f2ec61085ee6d604737e67fcfff9093c9424))
* **people:** resolve email:imap sender to existing person via email normalizer and resolve mix ex_dna ([b6c2773](https://github.com/www-zaq-ai/zaq/commit/b6c2773898b51c984546d0e3ca18f5804df7e6c6))
* **prompt:** replace the answering_prompt to support permission ([77f092c](https://github.com/www-zaq-ai/zaq/commit/77f092c82ad44fff132557c551bd9e7b183bee40))
* **rbac:** persist folder permissions, add person document list, fix credo/ex_dna/test warnings ([6642222](https://github.com/www-zaq-ai/zaq/commit/66422227d1749480046b921386a25063a1ce9b29))
* **retrieval:** properly handle errors when unexpected response is returned by an LLM provider ([4e8958e](https://github.com/www-zaq-ai/zaq/commit/4e8958e8f52cd064e211e2175886d7770e59074d))
* **security:** properly wire up missing encryption key errors into system config forms ([e12bb2d](https://github.com/www-zaq-ai/zaq/commit/e12bb2da438df1ca54956f4f549afc9fa56f24a9))
* **system_config:** resolve provider path using selected model id instead of first active model ([6aaa938](https://github.com/www-zaq-ai/zaq/commit/6aaa938793fb1b53e5eb00c641354ef0556454b0))
* **system_config:** restore searchable model dropdown on LLM config form ([93b586d](https://github.com/www-zaq-ai/zaq/commit/93b586dbead6a02454c8a68b486d2504efe0fcc8))
* tests on notification imap live, docs for insecure email html content, db checks on save only ([eb72465](https://github.com/www-zaq-ai/zaq/commit/eb72465305649224b74ef58d61bb2de78a4b746b))
* **ui:** display correct values in validation error messages ([9f9fc0a](https://github.com/www-zaq-ai/zaq/commit/9f9fc0a658f6009dd8b35c08f3a06ba1e3dca874))
* **ui:** update global font to Roboto ([bf3e747](https://github.com/www-zaq-ai/zaq/commit/bf3e7477725d234794a76e27795643e9c8067848))


### Performance Improvements

* **bo-accounts:** use aggregate user and role counts ([ccf60b7](https://github.com/www-zaq-ai/zaq/commit/ccf60b7332c7dcee923b757618d0f4164fefba32))
* **bo-ingestion:** merge job updates incrementally ([428e119](https://github.com/www-zaq-ai/zaq/commit/428e119d886b15ed1f79bb6164ee825017141c5e))
* **frontend:** tighten hook scheduling and remove inline hover js ([46f3a2e](https://github.com/www-zaq-ai/zaq/commit/46f3a2e93948d64fa14f43d21ab03e63fa0322a1))
* **ingestion:** optimize chunk storage and hybrid search limits ([571555c](https://github.com/www-zaq-ai/zaq/commit/571555c5b29415636792bc882c038bd84909a571))

## [0.6.4](https://github.com/www-zaq-ai/zaq/compare/v0.6.3...v0.6.4) (2026-03-28)


### Bug Fixes

* auto open url when app is running, add script in dockerignore ([cc34a1a](https://github.com/www-zaq-ai/zaq/commit/cc34a1a7828d58fd3baa5608e8b89cbb3aead8ae))

## [0.6.3](https://github.com/www-zaq-ai/zaq/compare/v0.6.2...v0.6.3) (2026-03-27)


### Bug Fixes

* **docker:** build docker image for arm64 platform too ([529a1e2](https://github.com/www-zaq-ai/zaq/commit/529a1e2bfaa800c10752cc0f52594d8b27db3417))

## [0.6.2](https://github.com/www-zaq-ai/zaq/compare/v0.6.1...v0.6.2) (2026-03-27)


### Bug Fixes

* **agent:** tolerate incomplete LLM responses (stop_reason: length) ([117e286](https://github.com/www-zaq-ai/zaq/commit/117e2868e5948a922d2586ce96ec14042a27efdb))
* **ci/cd:** stop double trigger of gitleaks action ([2411778](https://github.com/www-zaq-ai/zaq/commit/2411778e6f6c239cbb3f0f27369ab7468b6f5a89))
* **CI:** split steps into jobs ([f27d8ae](https://github.com/www-zaq-ai/zaq/commit/f27d8aeb749342111d6065ed288e375b7934a82b))
* **e2e:** seed telemetry rollups and add benchmark support to gauge and radar ([2be531e](https://github.com/www-zaq-ai/zaq/commit/2be531ee72841897db2041b7e24fd20751c47985))
* **llm:** fix issue [#166](https://github.com/www-zaq-ai/zaq/issues/166) ([cd4dd23](https://github.com/www-zaq-ai/zaq/commit/cd4dd233c878fd9c5fee387a2d5a64310e0cf607))
* **system:** create a ui llm, embedding, image to text and ingestion configuration ([a37e145](https://github.com/www-zaq-ai/zaq/commit/a37e145e02272bc02d0a9bac1b6da9ddf9deb631))
* **ui:** adjust display when sidebard is collapsed ([9bc5798](https://github.com/www-zaq-ai/zaq/commit/9bc57980c8ab5f4323c478c575650f0c25e33e76))
* **ui:** move user action under header profile and add Github card ([2a47683](https://github.com/www-zaq-ai/zaq/commit/2a47683f71df18b716a0bcca434911d0ad1909ae))
* **unlock:** create unlock and lock feature on the embedding ([5c2f4ff](https://github.com/www-zaq-ai/zaq/commit/5c2f4ff16cf7624a0cfe80e938bf52c497022e2a))

## [0.6.1](https://github.com/www-zaq-ai/zaq/compare/v0.6.0...v0.6.1) (2026-03-25)


### Features

* **sharing:** add public shared conversation view with copy-link UI ([#161](https://github.com/www-zaq-ai/zaq/issues/161)) ([cc29151](https://github.com/www-zaq-ai/zaq/commit/cc29151d7dd344e143fd96585427ac0462790de7))


### Bug Fixes

* **agent:** pipeline ([e4b4487](https://github.com/www-zaq-ai/zaq/commit/e4b448759ea67dce525c214ad89fc87070d17f66))
* **docker:** Expose the env for sensitive config encryption ([dd38e64](https://github.com/www-zaq-ai/zaq/commit/dd38e646ee1b67bae82b9a0d2c5832e68a8d9dab))
* **history:** extract shared History module and centralize key format ([9066f2a](https://github.com/www-zaq-ai/zaq/commit/9066f2a8a2d12796f8dff5dc793427efac6358a3))
* **ingestion:** preview on docker by providing sane defaults and updating docs ([6e7a29a](https://github.com/www-zaq-ai/zaq/commit/6e7a29a8c4d5ac7a5d2a87c357d02512fd72686a))
* **license:** load public key from .zaq-license package ([0120e67](https://github.com/www-zaq-ai/zaq/commit/0120e6744199574f05858502db7def1de995897d))
* **sharing:** correct commit type for shared conversation view ([04261ca](https://github.com/www-zaq-ai/zaq/commit/04261ca6f00bd71ddb935ce05bcb1e05bdaf18e0))
* **sidebar:** refresh locked menu items on license activation ([#159](https://github.com/www-zaq-ai/zaq/issues/159)) ([185c56c](https://github.com/www-zaq-ai/zaq/commit/185c56c1a4d500547fa0145b7787064d0cb99b4d))
* **telemetry:** 90D time range display based on actual Weeks. Simplify weighted average computation on time-series ([32f2f80](https://github.com/www-zaq-ai/zaq/commit/32f2f808f72115e72ded76f94cbe7ce7388caa6c))
* **telemetry:** code format ([434c6f0](https://github.com/www-zaq-ai/zaq/commit/434c6f098548e5abc45b3dbe0199f05fc9014edc))
* **telemetry:** consume weights for no-answer rate weighted average display ([9b47e37](https://github.com/www-zaq-ai/zaq/commit/9b47e37b9f4c4786766c9de46ce9b361f0a36bd3))

## [0.6.0](https://github.com/www-zaq-ai/zaq/compare/v0.5.0...v0.6.0) (2026-03-23)


### Features

* **accounts,engine:** add email field, notification center, and forgot-password flow ([fd347c3](https://github.com/www-zaq-ai/zaq/commit/fd347c3b835c9bb9c8febd34b866e2d0824a2a37))
* **bo:** create a knowledge gap page ([b8d52bd](https://github.com/www-zaq-ai/zaq/commit/b8d52bd14d1db6701a28aa1cf5cd9fbf68ba7c99))
* **channels:** add notifications channel with email/smtp configuration UI ([3075471](https://github.com/www-zaq-ai/zaq/commit/30754717aab6ce6fd03b449118bab2b9ac43cd00))
* **engine:** add Router for adapter-agnostic question dispatch ([df3a30b](https://github.com/www-zaq-ai/zaq/commit/df3a30b90cd18046b1d7f39805f856aa4a0c4fcf))
* **engine:** fix SME reply routing and stale question expiry handling ([9eecd3e](https://github.com/www-zaq-ai/zaq/commit/9eecd3e4170e2c1ddde3c5499f38aa9c12d89142))
* **hooks:** add generic hook system with sync/async dispatch and wire into Agent.Pipeline ([e863fc6](https://github.com/www-zaq-ai/zaq/commit/e863fc67bed204596acbf9aeff5a2cc6a91ea804))
* **hooks:** dispatch :feedback_provided hook with conversation history after message rating ([edc5eeb](https://github.com/www-zaq-ai/zaq/commit/edc5eeb998713abb8083e481d88d81acb32a7d31))
* **ingestion:** add Excel and Word document support with file grouping ([59eeffe](https://github.com/www-zaq-ai/zaq/commit/59eeffe94e92aa54d1f33f4596c2a166316bf03e)), closes [#77](https://github.com/www-zaq-ai/zaq/issues/77)
* **ingestion:** add PDF → markdown pipeline via Python scripts ([1a58ab4](https://github.com/www-zaq-ai/zaq/commit/1a58ab44b5679c1cfcb8439d75dc6e25418466b4))
* **ingestion:** persist image sidecars with metadata links ([7558ad5](https://github.com/www-zaq-ai/zaq/commit/7558ad5a0982524ae962cf6e7bff610222045baf))
* **ingestion:** role-based file access control with public sharing ([#97](https://github.com/www-zaq-ai/zaq/issues/97)) ([7508541](https://github.com/www-zaq-ai/zaq/commit/750854192fbbee9185d7c34bd2c51dd1cfc35ced))
* **ingestion:** support PNG/JPG ingestion and harden PDF pipeline path handling ([a226e62](https://github.com/www-zaq-ai/zaq/commit/a226e62ceadba7dddf073881aa6df505033a4717))
* **license:** add upload UI and replace file watcher with startup loader ([86c7e7a](https://github.com/www-zaq-ai/zaq/commit/86c7e7a94ff7d71709f01877d1b9b63219c5a7b6))
* **license:** fix feature key matching and enhance licensed features display ([009e2fd](https://github.com/www-zaq-ai/zaq/commit/009e2fd48d2872c5aa68b2397dc811a3befcb549))
* **license:** hook-based question dispatch and license lifecycle fixes ([fc6774a](https://github.com/www-zaq-ai/zaq/commit/fc6774acf3cdbfc1b42a40762d1f8744f7fa72be))
* **license:** provision Oban queues and crontab at runtime from licensed feature modules ([af70194](https://github.com/www-zaq-ai/zaq/commit/af70194dcf911d624e2482f0dce6c725aa49d406))
* **notifications:** implement notification center phases 1–5 and 7 ([67217cd](https://github.com/www-zaq-ai/zaq/commit/67217cd1bbd40c90596c7b9a64aaeac5875e5bcf))
* **notifications:** implement notification center with email/mattermost routing, delivery logs UI, and recipient filter ([90d680f](https://github.com/www-zaq-ai/zaq/commit/90d680ff71b1cd4f93c95bdcc8273dd6319ceae7))
* **notifications:** route welcome/reset emails through notification center and move delivery logs into channels ([3b9cdb4](https://github.com/www-zaq-ai/zaq/commit/3b9cdb4a41e046bcc50ea1cf14f4896ec5c34514))
* **oban:** move Oban to root supervisor and wire knowledge gap workers ([840ed3a](https://github.com/www-zaq-ai/zaq/commit/840ed3ad4e19fd55ba6bd40a6d375847104ae0ba))
* **oban:** replace Cron plugin restart with DynamicCron plugin supporting runtime schedule injection ([8f71636](https://github.com/www-zaq-ai/zaq/commit/8f716369c826147c70480ed825777c0ee41632e0))
* **retrieval:** centralize retrieval process ([d3f724b](https://github.com/www-zaq-ai/zaq/commit/d3f724bfeab944abbd553d983e8d524b78b2a7f2))
* **system:** add email config UI, welcome email, and password show toggle ([1ac7a0a](https://github.com/www-zaq-ai/zaq/commit/1ac7a0ac287ecf6f851906b6e049983040c87274))
* **telemetry:** add dashboard for knowledge base metrics ([b0fced4](https://github.com/www-zaq-ai/zaq/commit/b0fced466175ec777992c2f078984a8a4985a242))
* **telemetry:** canonical contract for chart producer &lt;-&gt; consumer based on hybrid struct payload implemented on metric card ([50cbae9](https://github.com/www-zaq-ai/zaq/commit/50cbae9f9b32ee9d0356330bbe75f9edae1d4c76))
* **telemetry:** collect data with specific telemetry pipeline, central data fetcher and preparation for telemetry sync in benchmark mode ([9e12a96](https://github.com/www-zaq-ai/zaq/commit/9e12a968ec2e8a95d682a98316ed06e3dd7e3b20))
* **telemetry:** enforce contract on all chart types ([3bec21f](https://github.com/www-zaq-ai/zaq/commit/3bec21fcb2d5d83e8a3ca274fe19ec858ccc22fa))
* **telemetry:** introduce struct for unified answers accross channels, wire up answer metrics into telemetry ([9bc656a](https://github.com/www-zaq-ai/zaq/commit/9bc656a4ff4a331e8a1794f96b4a670b3421c66e))
* **telemetry:** produce graph component and wire dummy data to evaluate dashboards ([f414474](https://github.com/www-zaq-ai/zaq/commit/f41447418550f1db610df407db615a8cb66763b7))
* **telemetry:** produce the LLM Performance dashboard and connect to main dashboard page ([306af61](https://github.com/www-zaq-ai/zaq/commit/306af61e14894951afdd8a71cf38aa5b387ac3c4))
* **telemetry:** wire up benchmark data as datasource and into charts ([c76125d](https://github.com/www-zaq-ai/zaq/commit/c76125d1854282235852c97753d301c975b03856))
* **telemetry:** wire up LLM calls ([d2a2d5b](https://github.com/www-zaq-ai/zaq/commit/d2a2d5bbb9f7ba0d4d89c42117b3133ce99e5350))
* **user:** enable a user profile page and add password change ability for own user ([9981606](https://github.com/www-zaq-ai/zaq/commit/9981606cbdeb171ab09aa024376aa4679e84d98e))


### Bug Fixes

* **bo:** Replace playground by chat ([0daeb11](https://github.com/www-zaq-ai/zaq/commit/0daeb115ca37ab6e93efdf1f67efdf9d57648bad))
* **db:** register Zaq.PostgrexTypes in production Repo config ([ec5efb6](https://github.com/www-zaq-ai/zaq/commit/ec5efb687fdf0f94491816fc654355358239c29d))
* **docker:** fix docker image ([6ca46e1](https://github.com/www-zaq-ai/zaq/commit/6ca46e1f95cdd9466176415218adfa9aa0f2fb92))
* **docker:** support python3 ([9fcbeb5](https://github.com/www-zaq-ai/zaq/commit/9fcbeb559477abbd3c04931390021ddbcb1e95b2))
* **email:** smtp configuration with enforced security, gmail smtp fix and centralized error message wiring ([0f7c0fb](https://github.com/www-zaq-ai/zaq/commit/0f7c0fbbf78d9d81c20505217f5dd8b7c314a730))
* **gitleaks:** avoid gitleaks check on dummy key in test env ([7a24e8d](https://github.com/www-zaq-ai/zaq/commit/7a24e8db51ee19a129533ec0aff7ce5e9b982e9d))
* **ingestion:** fix file preview, volume-prefixed sources, and real-time status badges ([5ae7eea](https://github.com/www-zaq-ai/zaq/commit/5ae7eea4c4ee58352951e6f0400891e6129b3e29))
* **ingestion:** fix file preview, volume-prefixed sources, and real-time status badges ([e24527e](https://github.com/www-zaq-ai/zaq/commit/e24527e7a14b73852dfb0fe13089bc3a6c898ef0))
* **ingestion:** keep sidecars aligned on delete, move, and rename ([6f9adf8](https://github.com/www-zaq-ai/zaq/commit/6f9adf8ec86d4787229a693ca580c02c1e4838bf)), closes [#119](https://github.com/www-zaq-ai/zaq/issues/119)
* **ingestion:** resolve paths against volume root, not hardcoded base_path ([#103](https://github.com/www-zaq-ai/zaq/issues/103), [#96](https://github.com/www-zaq-ai/zaq/issues/96)) ([30bc3bf](https://github.com/www-zaq-ai/zaq/commit/30bc3bfd60f6fd8c51648bc275c46720c1ac929a))
* **ingestion:** support spaces in file names and support jpg and png images ([9a9472f](https://github.com/www-zaq-ai/zaq/commit/9a9472fdffb4c2bb2711152f1cfb9c4f6e77ad14))
* **license:** move expiry logic to encrypted paid module and improve time-left display ([27bdafb](https://github.com/www-zaq-ai/zaq/commit/27bdafb8e91436684518c75c3efb9159d6a844e9))
* **license:** removed the file watcher, license should now be uploaded through a form in the BO ([0c3c500](https://github.com/www-zaq-ai/zaq/commit/0c3c50047afb691c84d8892f3b7b9d877b1e3aa2))
* **notifications:** address PR review — safe adapter resolution, atomic status transitions, channel validation, and consistent return types ([262ee49](https://github.com/www-zaq-ai/zaq/commit/262ee4982ade9c5a69f0cc391e9e75e074aa5f03))
* **preview:** resolve volume-prefixed paths in file preview/serving ([7274566](https://github.com/www-zaq-ai/zaq/commit/727456658e6a90774043b2f5d71b5945a908dfa7))
* **telemetry:** adjust labels and data association for 24h and 30D scales ([fdd666f](https://github.com/www-zaq-ai/zaq/commit/fdd666f6ab41e529ce730dfbfa4ea6244c982bd9))
* **telemetry:** code review comments ([94dd275](https://github.com/www-zaq-ai/zaq/commit/94dd2756564ddc69c4d26709edeb5acf15f7bab0))
* **telemetry:** credo and proper merge of new pipeline module ([f0075fb](https://github.com/www-zaq-ai/zaq/commit/f0075fbfa7aae10b58626a6bc7706cc3e9454729))
* **telemetry:** minor bugs in benchmark, baseline and secondary time series chart. Gauge zero value fix ([90430dc](https://github.com/www-zaq-ai/zaq/commit/90430dc7f20420314fe82f40e15969ff449bfa26))
* **telemetry:** properly integrate system settings form ([417a104](https://github.com/www-zaq-ai/zaq/commit/417a104c6fe33f0ba97884c26e4d7ddfef5fa94b))
* **telemetry:** wire x-axis labels in the time-series chart ([b915bc9](https://github.com/www-zaq-ai/zaq/commit/b915bc94d227f82d67b828e8b41419b87ab9e046))
* **tests:** buffer flush ([9f5d283](https://github.com/www-zaq-ai/zaq/commit/9f5d283834bd989d88fb2ae3dad6395c61c01e67))

## [0.5.0](https://github.com/www-zaq-ai/zaq/compare/v0.4.0...v0.5.0) (2026-03-16)


### Features

* **gitflow:** fix git actions to support gitflow ([0bf2929](https://github.com/www-zaq-ai/zaq/commit/0bf292922b5cf1be15c6bcd14bc0b9d8e5215732))
* **gitflow:** fix git actions to support gitflow ([1c3ad62](https://github.com/www-zaq-ai/zaq/commit/1c3ad62a773b4f5b028e6b997f47e30c0309beaa))

## [0.4.0](https://github.com/www-zaq-ai/zaq/compare/v0.3.0...v0.4.0) (2026-03-16)


### Features

* **engine:** conversation management ([#87](https://github.com/www-zaq-ai/zaq/issues/87)) ([84d3ebd](https://github.com/www-zaq-ai/zaq/commit/84d3ebda8423b9f6f385c538af8823a29526b5ce))
* implement RBAC engine — role-scoped ingestion and retrieval ([#86](https://github.com/www-zaq-ai/zaq/issues/86)) ([71fbbba](https://github.com/www-zaq-ai/zaq/commit/71fbbba958ac1b228295ad7234b96b46d092de94))

## [0.3.0](https://github.com/www-zaq-ai/zaq/compare/v0.2.0...v0.3.0) (2026-03-13)


### Features

* add multi-volume ingestion support ([#66](https://github.com/www-zaq-ai/zaq/issues/66)) ([3c7813f](https://github.com/www-zaq-ai/zaq/commit/3c7813f5616a7d5ec78f5b6b50645fd8303e9b85))
* Dev to main ([#49](https://github.com/www-zaq-ai/zaq/issues/49)) ([57188d6](https://github.com/www-zaq-ai/zaq/commit/57188d6135f3afae9db9e08486d34d1c561dd086))
* Dev to main ([#49](https://github.com/www-zaq-ai/zaq/issues/49)) ([#52](https://github.com/www-zaq-ai/zaq/issues/52)) ([5ab655c](https://github.com/www-zaq-ai/zaq/commit/5ab655c01d160611a8632917444cf8b2ae94ec49))
* increase password security requirements [#3](https://github.com/www-zaq-ai/zaq/issues/3) ([#11](https://github.com/www-zaq-ai/zaq/issues/11)) ([76836e8](https://github.com/www-zaq-ai/zaq/commit/76836e874ffb390a3169fddc729d6af3ad5cb29f))
* **ingestion:** local memory channel ([#28](https://github.com/www-zaq-ai/zaq/issues/28)) ([96ca943](https://github.com/www-zaq-ai/zaq/commit/96ca943217f3890864dbb83c5f7cb7fb7a2fbced))
* **ingestion:** local memory channel ([#28](https://github.com/www-zaq-ai/zaq/issues/28)) ([7e949cc](https://github.com/www-zaq-ai/zaq/commit/7e949ccf3538ee1d7a02717bedbc8f1fff827899))
* **rules:** Added Gitflow workflow with semantic versioning to AGENTS.md ([#44](https://github.com/www-zaq-ai/zaq/issues/44)) ([c431cf3](https://github.com/www-zaq-ai/zaq/commit/c431cf354a57ca6a2013753992b157378ae3d780))
* setup oc assistant in issue and PR comments for maintainers only ([#31](https://github.com/www-zaq-ai/zaq/issues/31)) ([b391708](https://github.com/www-zaq-ai/zaq/commit/b391708e441ea0c4ff3e9a6dc6cc413f4639ce03))


### Bug Fixes

* **agents:** enforce using serena ([#82](https://github.com/www-zaq-ai/zaq/issues/82)) ([c34df19](https://github.com/www-zaq-ai/zaq/commit/c34df1995aae1de9a2cac40e47c3cd84c4df3e95))
* mismatch coding style ([#74](https://github.com/www-zaq-ai/zaq/issues/74)) ([7074856](https://github.com/www-zaq-ai/zaq/commit/70748561b2c0d3f2220605e42bc35cd5314f2a26))
* **opencode:** Opencode setup ([#34](https://github.com/www-zaq-ai/zaq/issues/34)) ([6f85c6f](https://github.com/www-zaq-ai/zaq/commit/6f85c6f354da8e106fa95b1ab7f5a0d5a4a0bd91))
* **password requirements:** Added password validation feedback to user form. ([#40](https://github.com/www-zaq-ai/zaq/issues/40)) ([8433aba](https://github.com/www-zaq-ai/zaq/commit/8433abacfcbba8bef9354d7ad44ef4ea604185a4))
* workflow ([#68](https://github.com/www-zaq-ai/zaq/issues/68)) ([88a867d](https://github.com/www-zaq-ai/zaq/commit/88a867dc3d76e08a7cfa45ffd26383618529d0b9))

## [0.2.0](https://github.com/www-zaq-ai/zaq/compare/v0.1.0...v0.2.0) (2026-03-11)


### Features

* add authentication system for backoffice ([133f0c3](https://github.com/www-zaq-ai/zaq/commit/133f0c379775bc5a0afa4e07d5c4cc30e4108173))
* add chat playground with RAG agent pipeline ([3e85317](https://github.com/www-zaq-ai/zaq/commit/3e8531731489c5baca34ed410f2188833962f9c4))
* **agent & ingestion:** add supervisors and API controller (tasks 4.2, 4.3) ([f85640b](https://github.com/www-zaq-ai/zaq/commit/f85640b883773f45e1811eb57ea4facc866dd12c))
* **agent & ingestion:** migrate Agent & Ingestion foundation from zaq_agent ([8629289](https://github.com/www-zaq-ai/zaq/commit/86292896d4f9f5751dcd44b3a420aa9325625532))
* auto-discover peer nodes via EPMD, broadcast events through PubSub ([5900063](https://github.com/www-zaq-ai/zaq/commit/5900063bf2dd910d16aaf8029f556d23709178ca))
* **bo & ingestion:** add file management UI with modals and grid view ([6d9f58d](https://github.com/www-zaq-ai/zaq/commit/6d9f58d791039442c4afb3aff5373b97045a4e46))
* **bo:** add full CRUD ontology LiveView with visual tree ([e584b99](https://github.com/www-zaq-ai/zaq/commit/e584b99adc31a2771fc9ee7f9b70528ed370df7c))
* **bo:** add layout, user/role CRUD, and auth improvements ([6884803](https://github.com/www-zaq-ai/zaq/commit/6884803ba36d0d85621af92b5b377ae5620468f2))
* **bo:** add license page and revamp dashboard ([7cfc793](https://github.com/www-zaq-ai/zaq/commit/7cfc7938db9399955e6c643bce2329a28d6c12cd))
* **channels:** add provider index page and enriched Mattermost detail view ([0af42de](https://github.com/www-zaq-ai/zaq/commit/0af42de2c00fd092e6591974e9f2c9f7ea5cfbe9))
* **ci:** Add dev branch ([#13](https://github.com/www-zaq-ai/zaq/issues/13)) ([7f008d5](https://github.com/www-zaq-ai/zaq/commit/7f008d5ce5eebada1a3c73c762bd28c1490ef66e))
* **ci:** Install inotify-tools for `file_system` deps ([d897a9d](https://github.com/www-zaq-ai/zaq/commit/d897a9dd8be3fa88fb0a6f2cf120ba0b3a5f47a5))
* complete Phase 2 migration and add AI BO pages ([a1a9917](https://github.com/www-zaq-ai/zaq/commit/a1a991726af97fc4ada6ff285b7bf4845a37485d))
* **engine:** introduce Engine orchestrator with ingestion/retrieval channel architecture ([373bb5b](https://github.com/www-zaq-ai/zaq/commit/373bb5b1e183597e5781ea267d734be4b753083c))
* **ingest & bo:** Add BO Ingestion Management page ([c0d5fd8](https://github.com/www-zaq-ai/zaq/commit/c0d5fd8271f5dcb88fcb5c19799487eeb776cee7))
* **license:** add file system watcher for automatic license detection ([83fca99](https://github.com/www-zaq-ai/zaq/commit/83fca9966597f4e78a220e6a267e2a4fefd53d59))
* **license:** add license verification and BEAM module loader ([7429238](https://github.com/www-zaq-ai/zaq/commit/7429238f9c6c69ffa9a29ce5ffeb88d3b3e7ce69))
* **license:** integrate license_manager and ontology post-load pipeline ([741f2ea](https://github.com/www-zaq-ai/zaq/commit/741f2ea88f9d410eda1fe1c9e8f90a30f57d77b3))
* Mattermost retrieval channel picker + RAG pipeline integration ([37c38a4](https://github.com/www-zaq-ai/zaq/commit/37c38a46d811d1ee9e2b91e89ef0923eed97d72d))
* migrate DocumentChunker and DocumentProcessor (tasks 3.1, 3.2) ([a20d493](https://github.com/www-zaq-ai/zaq/commit/a20d493891d5772c80d316bc41720b27851159ed))
* multi-node distributed deployment + service availability gating ([11e6f4a](https://github.com/www-zaq-ai/zaq/commit/11e6f4a0932e8f3656e27e850d90dbbc56b89bb9))
* **playground:** UI/UX overhaul - redesign chat interface ([eaa6caf](https://github.com/www-zaq-ai/zaq/commit/eaa6caf2ace576d93deaa33b08df59453038ef07))


### Bug Fixes

* **ci:** use pgvector/pgvector image to fix missing vector extension ([d2dd650](https://github.com/www-zaq-ai/zaq/commit/d2dd6508894898765e0e228d496436eb8cfc5ad6))
* correct redirection logic when password change is required (on first login) ([a74cd9a](https://github.com/www-zaq-ai/zaq/commit/a74cd9aaa39f9ac27afe2d436538892945920b07))
* credo and wire credo inside precommit command ([20b5da8](https://github.com/www-zaq-ai/zaq/commit/20b5da8010ebf0932c21654cd82e0a8a6ff9c158))
* embedding storage, job retry loop, and ingestion lifecycle ([73f9cd3](https://github.com/www-zaq-ai/zaq/commit/73f9cd3a3f9bf3bd9e550c102038ccbdbe0b828e))
* **ingestion:** fix test suite for worker path resolution and mock contracts ([d65e110](https://github.com/www-zaq-ai/zaq/commit/d65e110f77a2a8bb86a8b77a466a11ea2ef11990))
* resolve credo nesting warnings, format and add CI pipeline ([6a00eb4](https://github.com/www-zaq-ai/zaq/commit/6a00eb441ee236691cdb7412a3500b70e759d372))

## Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
