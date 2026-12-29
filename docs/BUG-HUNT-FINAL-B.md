# BUG-HUNT-FINAL-B — VeilVault 一次性全覆盖终审 B 片（组件+材料+隐私+复现路径）

结论：FAIL（2 项未闭环，均不在 B 片改动范围）+ 本片内真问题已修。2026-12-29 实跑：修前 drift 双 PASS、datahash PASS、test_bug17 7/18 FAIL；修后组件源与 zip drift 预期 FAIL（待重打包）。v16 事实基准：Vault 0xf79eA49D96e22267Abb90C72501d14A9e7a5a417、VaultFactory 0xEE02e8030b4A4E4aDE08a5DBa49a9B5c396Addf7、LauncherFactory 0x4b8AfE34329fBea5DB58bDaadFE6B96049C92D90、Launcher 0xB96ACEBD3C1321F2B2145e30399BCDA2C7553Db6、Token 0x05Cd190eb561e238b44f665C644257A790487777、Pool 0x6eA8b305D9E3bb97C59d3562AbFE6Ae2707Ba94e、0/16 面额 2.0、revenue 175.575/unallocated 143.575、forge 110、vault zip 26740B sha256 c6b877a636c6234c977ed5660e22f8ab40fb38eaf1da4fbea91ca50f1525f700、launcher zip 4596B 489b5b874e5644c6cffe1ca76c33fb7ad31e3b59311f5c4a2097a4b8ebb6b614。

范围遵守：只改 submission/repo-public/vault-component、launcher-component 组件源与材料文本（README/X稿/清单/TG稿/DEPLOY/App 三处 index.html）；未部署、未推送、未碰 PC/合约源码/STATUS、未手改 zip、未发 TG/X。

## 未闭环 FAIL（需母窗/他片处置）

1. **test_bug17_offchain 本地 7/18，11 FAIL**（repo-public 布局与根目录布局同结果）：严格 JSON（verify_datahash 重复键/NaN/深嵌套/超大叶表、build_epoch loader）与 zip 硬化（extra/duplicate/traversal/CRC/local-central 名不一致/解压炸弹）**未同步进本树** tools/verify_datahash.py、tools/build_epoch.py、tools/verify_vault_package.mjs（根目录与 repo-public 两份 md5 相同、均无硬化）；claim_epoch/deploy 两处 strict loader PASS。材料原「18/18/四处严格/zip 硬化」与本树不符，已在 README/清单/DEPLOY 如实降档标注（7/18、同步后 18/18 为门槛）。工具不在 B 片范围，未改。
2. **zip drift 修后 stale（预期）**：FINAL-B 改了两组件 Component.tsx+i18n.json，drift 实跑双 FAIL（vault: Component/i18n != source，VaultABI/manifest PASS；launcher: Component/i18n != source，manifest PASS），zip sha256 本身仍对上打包值。须重打包+check/e2e/package/verify 全重跑+哈希回填材料后才可交 TG/推送。材料已逐处标注。
3. 范围外陈旧副本（未改，报母窗）：`submission/launcher-component/veil-launcher/Component.tsx` 仍绑 v13 LauncherFactory 0xbff704dd027eA033FD6642BAb181974646Eb2d19（repo-public 为 v16）；`ui/preview.png` 仍 v15 图（Vault 0x2fB3…2541、unallocated 279.740），repo-public/docs/preview.png 已 v16。建议删陈旧副本或同步，勿误用。

## 主清单逐项

### 1. vault 组件渲染面 — 修后 PASS（待重打包 e2e 复验）
- 绑定检查 FAIL→已修：launcher 行误标 `binding.vault`（无 binding.launcher 键）→ 新增 en/zh 键+映射；`binding.vault`「manifest 无 vault 地址」、`binding.proofTokenNote`「vault 保持未验证」为 17C 前旧口径，与钉扎+externalContracts 矛盾 → 改现行口径；mismatchWarning 补 launcher/vault。chain/factory/token/vaultTaxToken/launcher/vault 六项齐。
- factory provenance FAIL→已修：原无条件读 EXPECTED_LAUNCHER 的 vaultFactory()，克隆 vault 也显示真 launcher 的 factory；改为仅当 vault.launcher()==钉扎 launcher 时才读（兼守 manifest externalContracts 声明约束），token 绑定同理改读 launcher.token() 为准、host 字符串降 unverified 参考。
- phase 门控 PASS：phaseOf 边界与合约一致（==claimStart 开、==deadline 仍开、closed/exhausted 优先），chainNow 锚点、选中 epoch 重读、按钮禁用不隐藏。
- digest 预览 PASS+修：本地 EIP-712 复算+链上 claimDigest 交叉核对；修 stale digest（输入变更先清 onChainDigest）；preview 面额在 decimals 未读到时原按 18 默认显示 → 改为 snapshot 到位才显示；proof 长度加 leafCount 期望深度校验；linked 地址补 launcher/钉扎三址。
- symbol sanitize PASS+修：bidi/零宽/tag/控制符剥离在位；slice 按 UTF-16 可能劈代理对 → 改按码点截 16；tax token 符号清洗后回退误用 "quote" → 回退 "token"。
- 金额/decimals PASS：decimals 读失败整载失败不静默 18；formatTokenAmount 面额 4 位/预览 6 位/unallocated 3 位。
- i18n PASS：en/zh 各 115 键（修前 113）逐键齐全，t() 使用键无缺失（脚本核）；`preview.eip712NotImplemented` 键名与现行 EIP-712 矛盾 → 改名 eip712Required；connectWallet 文案兼 sync 场景修正。
- 错误态 FAIL→已修：loadData 失败原静默吞、指标永恒「读取中」→ 新增 loadFailed 告警（en/zh）；未连接态 PASS（walletRequired+按钮禁用+switchNetwork）。

### 2. launcher 组件 — 修后 PASS
- reads 字段对 ABI PASS：manifest 8 字段（raised/targetRaise/saleDeadline/launched/cancelled/token/pool/boughtTokens）逐项对 VeilLauncher 公开变量/ABI 类型一致。
- 状态判定 FAIL→已修：snapshot 存在但 launched/cancelled 为 null 原判「募集中」，已过 saleDeadline 未发射仍「募集中」→ 新增 expired（退款开放）三语键、null 判 unknown；raised 加占目标百分比、saleDeadline 附 UTC 时间。chain 断言+factory/launcher UNVERIFIED 标注 PASS；注释 v9 残留已清。

### 3. App（docs/index.html 三处一致）— 修后 PASS
- 三处 md5 一致（修前 88628acc…、修后 3717f687…，docs/ui/repo-public-ui 同步同改）。
- 地址常量/快照数 PASS：六址、0/16、2.0、175.575、143.575、claimStart 1798603775=2026-12-30 12:09:35 CST（date 实算）。
- 阶段判定 FAIL→已修：`rpc()` 只接受字符串 result，eth_getBlockByNumber 返回对象必抛，链时间永远回退本地钟 → 放行对象+字符串结果校验；exhausted 阶段缺失 → 补；RPC 失败时 bindChain/bindToken 停在 checking → 标 UNVERIFIED。
- EIP-712 文案 PASS：domain VeilVault/1、legacy 不验过；本地 keccak 空向量 c5d246… 与 claimDigest(1, 0x…dEaD)=0x5fb88eed… 与 Python 独立复算一致；node --check PASS。fmt 18 位小数假设已注释标明（MockUSD）。
- 页脚「v16 package pending repackaging」旧话 → 改打包事实+FINAL-B 待重打包标注。

### 4. 材料一致性 — 修后 PASS（除未闭环 1/2 标注项）
- grep 全量核：README/X稿/清单/TG稿/DEPLOY/srt 现行行地址/数字/版本对 v16 事实一致；历史行（X稿 v6–v15 更新行、DEPLOY v15 及更早块、README Historical note）均有历史标注，未改。
- 「占位/pending repackaging/待回填/待升 v16/未打包」残留成片 → 全清，改为打包事实+FINAL-B 待重打包标注；TG 稿填实 26,740B/artifactId/单一 vault sha（原混排 launcher 哈希）、草稿消息同填；X 稿配图建议改 v16 现行（并警告 ui/preview.png 仍 v15）；X 主帖「epoch 1 open」改「opened, claims not yet open」防误读挑战期可领。
- 预览图亲读：docs/preview.png v16（0/16、143.575、v16 址、not Workbench）PASS；ui/preview.png v15 FAIL（范围外，见未闭环 3）。
- 视频：mp4 71.97s、srt 8 段与 contact-sheet 8 帧逐帧对（scene6 v16 0/16/2.0/Dec 30 12:09 CST/110 tests，scene7 钉扎+preview pending，scene8 诚实边界）PASS；srt「Epoch 1 open」有帧内「stealth claim only after it」澄清，不单独改 srt 以免与烧录字幕脱节。
- README launcher「asserts chainId/factory」与组件不符 → 改 chain-only+UNVERIFIED；factory 绑定描述改现行读法；drift 注释残句修复。

### 5. 隐私边界文案 — PASS
逐处核（README Honest privacy/economic limits、组件 subtitle/notices.privacy、launcher privacyNote 三语、App sub/honest limits、X 主帖、清单材料口径、TG 草稿、srt 1/7/8、视频帧 1/7/8）：假名非匿名、operator 知映射、16 叶至多 4bit 且收缩、calldata 明文 ephemeral、基类未迁不冒充 enable、preview link pending，处处在位；过夸词 grep（anonymous/untraceable/unlinkable/ZK/enable）无裸夸大残留。组件 flow.description「切断金额与仓位关联」有 subtitle+privacy 告警同屏限定，不构成匿名宣称。

### 6. README 复现路径实走 — 部分 PASS（forge/工具同步卡住已记录并修文档）
repo-public 布局逐条实跑：
- `verify_datahash.py docs/epoch-1-leaves-v16.json --expect-root/--expect-vault/--expect-chain` PASS（root/dataHash 复算一致）；v9–v16 叶文件逐个 PASS；`--self-test` 10/10 PASS。
- drift 双命令：修前 PASS、修后预期 FAIL（见未闭环 2）。
- 离线测试：test_bug15 PASS、test_bug16 PASS（28）、test_deploy_interrupt PASS、test_bug17 7/18 FAIL（未闭环 1）。
- `forge test` 本机无 forge，未跑（110 数字以测试函数计数 15+94+1 与材料互核）；pip 依赖未装（不联网装包），build_epoch 本机缺 eth_hash 且 `--help` 无参数处理会 FileNotFound——README 已注明 eth_hash 依赖，未宣称 --help。
- 文档修复：Tests 节新增离线命令块（含 test_bug17 7/18 现况），18/18 宣称降档。

### 7. zip/verify — 修前 PASS，修后 stale 待重打包
- 修前 drift 双 PASS、zip sha256/尺寸与事实一致；vault zip 内 package-metadata artifactId/template 0.1.56/runtime git head 与 README 一致，e2e blocking 0。
- manifest externalContracts（vault+launcher）与组件硬编码 EXPECTED_VAULT/LAUNCHER 一致；bindings factory/token、launcher manifest factory 与硬编码一致 PASS。
- 修后 drift FAIL 明细见未闭环 2；未手改 zip。

## 改动文件
- 组件源：submission/repo-public/vault-component/veil-vault/{Component.tsx,i18n.json}、launcher-component/veil-launcher/{Component.tsx,i18n.json}
- 材料：submission/repo-public/README.md、submission/X-POST-DRAFT.md、submission/SUBMISSION-CHECKLIST.md、ui/TG-HANDOFF-DRAFT.md、contracts/DEPLOY.md（仅文本）、App 三处 index.html（submission/repo-public/docs、submission/repo-public/ui、ui）
- 本报告：BUG-HUNT-FINAL-B.md
