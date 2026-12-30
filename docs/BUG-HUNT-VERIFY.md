# BUG-HUNT-VERIFY — VeilVault 终审独立复核（2026-12-30，用户「我不信你全查完了」「继续查」）

结论：ISSUES。分母全枚举、canary 3/3 变红，但新查出真问题 2 组（合约 1、脚本 1）
+ 材料不一致 1 组 + 低危面若干，故不报「查完」。另一路正在部署 v17，
本地源码与部署路冲突面只报告不落改（见末节处置）；合约修复若 v17 已按
42f83ef 部署则构成 v18 候选等批，不擅自重部署/推送。

基线：仓 main 42f83ef 终审源码（本地 contracts/ + submission/repo-public/
与 PC C:\AI\veil-vault-repo 三处哈希逐文件对齐，见 §2）；材料 v16/v17
版本号差异本身不计 bug，只计同基线内自相矛盾。

## 1. 固定分母（枚举实数）

- 合约：5 文件（FlapTypes 224 行 / VeilBeacon 156 / VeilFactories 362 /
  VeilLauncher 584 / VeilVault 847）。external/public 函数：FlapTypes 接口
  14（IPortal 8 + IERC20 6，非实现）、VeilBeacon 5（+2 ctor/fallback/receive）、
  VeilFactories 18（两工厂各 9，含同名）、VeilLauncher 20、VeilVault 26
  （含 IVeilLauncherRoles 接口 3）；public 状态变量 getter：Beacon 5 /
  Factories 14 / Launcher 32 / Vault 29。实现入口合计 66 函数 + 80 getter
  + 5 ctor + fallback/receive 3，逐个亲读源码（非只看终审覆盖表）。
- 脚本/工具（repo 面）：contracts/script 3（deploy/claim_epoch/mine_salt）+
  tools 非测试 3（build_epoch/verify_datahash/verify_vault_package.mjs）+
  测试 5；本地额外面：resume.py/resume_v6.py/sync_claim_1226.py（均头部
  自杀守卫）、verify_privacy_1227.py。入口参数逐个枚举：claim 7 flag、
  deploy 0（见发现 S1）、mine_salt 1 位置参、build_epoch 2 位置参、
  verify_datahash argparse 6、zip 校验 8 flag；env：VEIL_RPC/RPC2/
  EXPECT_VAULT/SALT/OPERATOR/META_CID/FORCE_NEW_DEPLOY。
- 组件渲染面：vault Component 815 行（112 t() 键、6 binding check、
  claim/sync 两动作、preview 面）、launcher Component 107 行（23 messages
  键、8 manifest reads）、VaultABI 34 函数、两 manifest、i18n vault en/zh
  各 115 键逐键齐、launcher en/zh/ko 各 23 键逐键齐；App docs/index.html
  = ui/index.html 哈希一致（46398fac…），161 行全读。
- 材料：repo-public 全 46 文件逐个列账（README 488 行、docs 12、
  组件 7、tools 8、contracts 12、ui 3、.gitignore）；仓外材料面
  submission/X-POST-DRAFT、SUBMISSION-CHECKLIST、contracts/DEPLOY.md
  grep 核数字。

终审 19 项映射：A1 记账→Vault 全部记账函数；A2 权限→四合约角色矩阵；
A3 升级→Beacon+两工厂 upgrade；A4 外部调用→Vault/Launcher _staticUint
等；A5 时间→epoch/sale/pending 边界；A6 事件→全部 event 定义；
A7 入口→66 函数表；A8 deploy；A9 claim；A10 builder；A11 verify
（datahash+zip）；A12 依赖构建（foundry.toml/版本钉）；B1 vault 组件；
B2 launcher 组件；B3 App；B4 材料；B5 隐私文案；B6 README 复现；
B7 zip/verify。映射不到的面（本轮补查）：①本地额外脚本 4 个；
②deploy/mine_salt 入口参数面（终审只查了 claim 未知参）；③角色==quote
的 launcher 侧（终审查了 operator==quote、guardian 轮换到 token，
漏 guardian/creator==quote 初始化）；④App 页脚 zip 哈希与 README
pending 残句（重打包后未同步）；⑤组件输入长度面；⑥claim pending
跨 epoch 覆盖面。

## 2. 对抗抽查（假设终审错）

- 17B/17C 丢失类复发检查：本地 = repo-public = PC（ssh msi-direct
  只读 Get-FileHash）12 文件哈希全对齐：5 合约、claim 88562602…、
  deploy 70c70b28…、build 6f1322ca…、verify_datahash 886f57e6…、
  zip 校验 d3023191…、test_bug17 83eb74af…、test_final_a d9e62905…。
  本轮未再丢失。
- 离线套件 repo 布局实跑：test_bug15 PASS、16 PASS（28）、17 18/18、
  final_a 48/48、deploy_interrupt PASS、verify_datahash --self-test
  10/10、v16 叶文件 root/dataHash 复算 match。终审 PASS 项成立。
- forge 本地 1.11.0（非 PC 1.5.1 定版口径）/tmp 副本 plain：
  120 PASS + 0 FAIL + 0 SKIP（15+105；fork 未跑需 RPC+新盐）。
  与终审 121 含 fork 口径一致（120 plain + 1 fork）。
- zip drift 实跑双 PASS（vault 27,368B 7c165170…、launcher 5,117B
  0080e51d…，源==zip 逐文件），与 README「drift FAILS by design」
  文字矛盾（发现 M1）。
- i18n/ABI：vault 115/115 键齐、launcher 23×3 齐、VaultABI 34 函数
  全在合约源码有定义；过夸词 grep 无裸 anonymous/untraceable 残留。

## 3. Canary（/tmp 副本，验完清除回读不存在）

1. 合约：MAX_EPOCH_BPS 2500→9000，forge plain 119 PASS + 1 FAIL，rc=1 红。
2. zip：翻转 zip 第 500 字节，verify drift sha FAIL + inflate FAIL，rc=1 红。
3. 材料：README 哈希 7c165170→7c165171，一致性检查 False 红；
   同检查对真实 App 页脚亦 False（发现 M1 的实证，非 canary 误报）。

## 4. 新发现（先实证 FAIL，未落改，理由见末节）

### C1（中）launcher 初始化不拒 guardian/creator == quoteToken，募资后发射必爆
VeilLauncher.initialize 只查 operator==quote（BUG-HUNT-7），guardian/
creator==quote 未查；VeilLauncherFactory.newLauncher 同样未查
creator/guardian vs quote。而 VeilVault.initialize 拒 guardian==quote。
/tmp 探针测试实证：guardian==quote 的 launcher 经 beacon proxy 初始化
成功，同一 guardian/quote 建 vault 必 revert。即 creator 选 quote =
工厂 guardian 地址（若该 token 是 Portal 启用 quote 对）或克隆路径，
募资满额后 _launch→newVault 全回滚，贡献锁到 saleDeadline（最长
30 天）或 creator cancel（guardian 是 quote 合约、cancel 权威已死，
只剩 creator 一方）。资金可退、不丢，但锁定期+发射失败。
外部对照：角色分离审计通例要求 brake/approver/treasury 两两不重合
（Hashlock InstaSwap 审计 Q 类发现同型：guardian 检查漏 approver）。
修法：launcher initialize + factory newLauncher 补
guardian/creator != quoteToken（及 creator != token 预测址已在 schema
提示 operator，guardian 同理靠 vault 侧兜底即可，quote 是可达面）。

### S1（中）deploy.py 不查 argv，--dry-run 笔误即真部署
claim_epoch FINAL-A 修了未知参数（--dryrun 真广播），deploy.py main()
全文无 sys.argv 引用：`deploy.py --dry-run`/`--help` 都会走完整部署
流程（付费 tx）。AST/ grep 实证。修法同 claim：未知参数 BLOCKED，
只允许零参（或显式 --self-test 若要保留）。
同类低危：mine_salt.py 把 `--help`/空白串当 seed prefix（可预测盐，
显式传参才触发）；claim_epoch pending 闸只认同 vault/epoch，
跨 epoch 的 claim-pending.json 会被新广播 atomic 覆盖丢记录；
build_epoch chainId/epochId 超 2^256 时 to_bytes 抛 traceback 非干净
BLOCKED；verify_datahash --self-test --legacy-file 非严格加载且叶数
无界（本地自检面）。

### M1（材料）重打包后三处文字未同步，与实物矛盾
- App 页脚（docs/ui index.html）：仍写旧 zip sha c6b877a6…「FINAL-B
  fixes pending repackaging…zip does not yet contain those fixes」，
  实物已是 7c165170… 且 drift PASS 含修复。
- README Repository layout：哈希已更新 7c165170…，但同段仍写
  「pre-FINAL-B package / drift currently FAILS by design / must be
  re-run after repackaging」；drift 命令注释同残句。实跑 PASS。
- README Tests 节：仍 110 tests / plain 109+1（终审后应 121 含 fork /
  plain 120+1）、test_bug17 注释自相矛盾（「18/18 re-verified — the
  hardening is not yet synced into this tree」）、离线命令清单漏
  test_bug_final_a_offchain.py。仓外 X 稿/清单/video 110 tests 属
  v16 时点材料，v17 同步时一并升，不单独计。
修法：部署路 v17 材料同步时按实物改三处，改后 drift+grep 回读。

### 低危面（记录不修或随手修）
- vault 组件 epochIdInput/proofInput 无长度上限，超长数字串每渲染
  BigInt 解析（自伤 DoS 面）；previewConfirmed 不随 proof 变更重置
  （proof 不在 digest 内，影响小）；binding unverified 仍可 claim
  （vault/chain 已钉 verified，launcher 未读到时 unverified 放行，
  与 17C 口径一致但值得知情）。
- launcher 组件 expired 用本地钟（vault 已改 chainNow，launcher
  snapshot 无链时间，时钟偏斜误标 refunds open）；raisedPct 负数/
  超大 deadline Number 精度。
- App JS keccak 填充与 FINAL-A Python 同型 latent bug（len%136==135
  多垫一块），但现行 digest 输入长度（160/96/66/字符串）均不命中，
  不影响现行 digest；改通用函数时顺手修。
- zip 校验：scaffolding 前缀外条目大小写重名（Windows 解压覆盖面）、
  local header CRC/尺寸不与 central 对照（data-descriptor 注释已
  说明 central 权威）；compare-source 跟随源树 symlink。
- 合约残留（终审已披露不重报）：pool 轮换、工厂轮换不传播、
  滞留资产无 sweep、ephemeral 跨 epoch 靠 reserved 清单。
  另克隆面 vault initialize 容忍 taxToken/quoteToken == launcher
  （工厂路径不可达，自伤面）。

## 5. 处置与未落改理由

部署路正在部署 v17 且本地文件 mtime 截至复核时未见今日改动，
但合约/脚本/组件/材料均在部署同步面内，本轮按任务令只报告不落改，
避免踩部署路。建议母窗：①C1+S1 若 v17 未部署完且部署路能吸收，
随 v17 修（合约改动须重跑 forge 全套+离线+重打包）；若 v17 已按
42f83ef 部署，C1 构成 v18 候选等批，S1/M1 纯脚本材料可随仓同步
不需重部署。②不报「全查完」：分母已全覆盖、canary 全红，但
C1/S1/M1 未修前终审结论应降为 ISSUES。
