# BUG-HUNT-FINAL-A（2026-12-29，一次性全覆盖终审 A 片：合约+脚本+工具）

基准 v16（chain97 Vault 0xf79eA49D96e22267Abb90C72501d14A9e7a5a417，
16 叶面额 2.0，0/16，forge 110）。用户令「一直查一直有问题
能不能一次性解决好」：本片按 12 项主清单逐项 PASS/FAIL 实证，
真问题先负对照再修+回归。只改本地 contracts/src、contracts/test、
contracts/script、tools 与 submission/repo-public 对应副本；
**未部署、未推送、未碰 PC/TG/X/HackQuest/主网，未改组件/材料/STATUS**
（母窗汇总）。链上 v16 与线上仓仍是本片修前版，修复随下一全流程上线。

## 头条发现：17B/17C 修复曾丢失（回归实证）

开工实跑 `tools/test_bug17_offchain.py` 本地 **7 PASS / 11 FAIL**：
17B 的 verify_datahash 严格 JSON + 叶数界前移、build_epoch 严格
加载器，17C 的 zip 硬化，在本地与 repo-public 副本中均不存在
（verify_vault_package.mjs 时间戳停在 12-27），而 STATUS v16 行
记「离线 test_bug17 仓布局 18/18」。即修复在某处存在过、同步时
被旧版覆盖。本片按 BUG-HUNT-17B/C 报告规格重做落地并加强，
修后本地与 repo 布局均 18/18。**教训入账：离线套件必须在同步后
于目标布局实跑，报告数字不算证据。**

## 本片新修真问题（负对照 → 修复）

### 合约（atk18 新增 10 测试，forge 实证 PASS）
1. **VeilBeacon 构造器无 proxy/owner 检查**：upgradeTo 拒 proxy 作
   实现，构造器不拒——beacon 出生指向另一 beacon 的 proxy 时
   kind/layout/initialized 全转发，内层 beacon owner 可绕过外层
   owner+布局指纹升级全舰；owner==implementation/==beacon 自身
   冻结升级。修：构造器同 upgradeTo 检查。
2. **VeilVault quote==taxToken 可初始化**（克隆/直连）：dispatch/
   claim 记账自引用。修：initialize 拒绝。
3. **克隆 launcher 绕过工厂边界**：claimDays/saleDays 上下限只在
   工厂，指向工厂 beacon 的自部署 proxy 可初始化 claimDays=1
   （launch 时 vault 拒绝、募资后才爆）或 saleDays=65535（贡献
   锁定数百年）；guardian/creator=hub/factory/this 时刹车接在
   不能行动的合约上。修：initialize 内建 saleDays 1..30、
   claimDays 7..90 与角色分离。
4. **身份字符串非法 UTF-8**：name/symbol/meta 任意字节进
   description() JSON 与 Portal token 身份，严格 JSON/ABI string
   解码器下游崩。修：严格 UTF-8 校验（拒 overlong/代理对/截断/
   >U+10FFFF；CJK/emoji 放行，atk18 实证）。
5. **Launcher token 读数无限气+return-bomb**：contributeQuote/
   refund/claimContributor 的 interface balanceOf 转发 63/64 gas
   并拷贝全部 returndata，烧气/回弹 quote 砖掉测量（vault 14A
   已修，launcher 漏）。修：同 vault 的限气精确尺寸 _staticUint
   （balanceOf/allowance 100k 上限），contribute 余额倒退显式拒。
   负对照以 gas 上限断言（修前吃满 1M stipend，修后 <400k 且
   贡献保留可重试）。
6. **Portal 返回零 pool 仍记 launched**。修：token/pool 零地址
   launch 整体回滚。
7. **工厂角色分离缺口**：creator=hub/工厂/beacon（cancel 权威
   死）、newVault operator=launcherFactory/beacon/token（永不能
   开 epoch，合法路径不可达、纵深防御）。修：两工厂补检。
8. **Launcher guardian 可轮换到 token 合约**（propose/accept 均
   未查 token）。修：两处补检+accept 全量复检。

### 工具/脚本（tools/test_bug_final_a_offchain.py 新增 48 检查）
9. **verify_datahash 纯 Python Keccak 填充边界 bug**：消息长
   %136==135 时 pad10*1 应为单字节 0x81，旧循环多垫一整块——
   约 1/136 的 canonical JSON 长度与 eth_hash（builder/deploy）
   算出不同 dataHash，合法叶文件在挑战期内假 MISMATCH。
   verify_privacy_1227.py 同病同修。空/abc 向量不变，134 不变、
   135 修正（新值入测试）。
10. **严格 hex 全线**：bytes.fromhex 容忍内嵌空白，64 字符带
    空格的「叶」解出 <32 字节仍能「复算通过」；int 叶被 str()
    当十进制 hex；地址同病（40 字符带空格解出 19 字节地址）。
    build/verify/deploy 三处 dataHash 与地址解析统一精确正则；
    epochId 拒 float/str 截断；ruleVersion ≤128。
11. **builder ephemeral==快照 holder/funder 未拒**：该叶只能由
    已知方领取且 claim calldata 点名——匿名集 padding+关联。
    修：硬拒。strict_amount 拒非 ASCII 数字（阿拉伯数字被
    int() 解析、上标数字崩溃）。CLI 严格 JSON+64MB 上限；
    proof 包输出拒覆盖输入。
12. **verify_datahash 双键不一致**：epochId/epoch_id、
    dataHash/data_hash 并存不一致时静默取一。修：不一致即拒。
    （17B 重做：严格 JSON、叶数界在 Merkle 前、16MB 上限。）
13. **zip 硬化重做+加强**（17C 规格）：重复/穿越/绝对/盘符/
    反斜杠名、加密、zip64 哨兵、多盘、EOCD 尾随数据、本地/
    中央名与 method 不一致、CRC32+声明尺寸逐条验、条目 ≤512、
    单条 ≤32MB/总量 ≤64MB（inflate maxOutputLength）、symlink
    条目拒、drift 拒前缀内多余条目（前缀外脚手架放行但过结构
    校验、目录条目放行）、未知/重复/游离参数拒、sha256 格式验。
14. **deploy.py 损坏 checkpoint fail-open**：deploy-output.json
    解析失败曾读作「无部署」，首个 checkpoint 直接覆盖——双部署
    +记录销毁（17B 严格解析反而扩大触发面）。修：fail-closed，
    VEIL_FORCE_NEW_DEPLOY=1 时归档后才继续。archive 后缀改
    time_ns（同秒重跑曾覆盖上一归档）；ephemeral 密钥原子
    fsync 写（原无 fsync，openEpoch 后 OS 崩溃丢唯一钥匙）；
    META_CID >512 预检、零盐预检、token 非 7777 结尾事后硬停、
    operator 钥匙文件损坏干净 BLOCKED、artifact abi/bytecode
    形状预检、面额档扩展至合约地板 0.001（select_denomination，
    175.575→2.0、311.740→2.0、320→5.0 入测试）。
15. **claim_epoch 未知参数静默忽略**：`--dryrun` 笔误即真广播。
    修：未知参数 BLOCKED。stealth 文件创建竞态：两并发运行
    mkstemp+replace 互相覆盖钥匙文件、赢家地址的钥匙被输家
    覆盖——改 tmp+os.link 原子不覆盖。pending 闸：上轮崩溃留
    claim-pending.json 且 tx 未知/已成功时拒再广播（已知回滚
    则归档放行，--ignore-pending 显式覆盖），不再覆盖 pending
    记录。claim-output 归档后写。事后余额改读链上 quoteToken
    （deploy-output 从未写 quote 键，旧版硬编码 MockUSD 报假
    余额、native quote 成功后崩）。ephemeral 列表校验+与链上
    leafCount 对账。RPC2 头龄闸。锁只删自己的（pid 核对）。
16. **mine_salt**：多余参数拒、空前缀拒（公开可预测盐）。

## 主清单逐项结论

（forge/离线数字见文末实证节；FAIL 项均已修并回归）

1. **合约记账 PASS**：dispatch→sync 余额增量记账；unallocated/
   accounted/reserveShortfall 不变量 accounted = unallocated +
   未领储备 − reserveShortfall 在 sync 增/缺、veto/close/
   emergency 吸收、claim 五路径逐式核对成立（atk5/10/12 +
   fuzz conservation）。epoch 预算 ≤25% unallocated、滚动 7d
   ≤50% 窗基（精确滚动、veto 除外、emergency 计入、dust 不钉
   基，atk9/11）、面额 {1,2,5}×10^k + 0.001 地板（atk11/12）、
   claimedCount/totalClaimed 单调、退款/取消全额+refundTo
   （atk6/10）、contributor 代买下限 MIN_CREATOR_BUY 40 万 +
   Portal minOutput 双闸（atk12）、fee-on-transfer 贡献按实收、
   claim 费由收款方承担已披露 schema、quote 不可变且
   newVault 强制与 launch params 一致（无 quote 切换面）。
2. **权限 PASS（修 2/3/7/8 后）**：operator/guardian/creator/
   hub/factories/beacons/token/quote 全分离矩阵（atk6/7/12/15/18）；
   guardian 两步轮换+7d 过期+cancel（vault/launcher/两工厂）；
   operator 一步轮换自动 veto 挑战中 epoch；pending 过期不堵
   claim、过期 pending 被用作 stealth 后再提名被拒；角色拒
   预编译 <0x100、拒已用 stealth/ephemeral；角色为合约地址
   允许（multisig guardian 是正当用法，stealth/ephemeral 才拒
   code）；initialize 一次（实现禁用+proxy 强制 init 并验
   storage，atk9/13）。
3. **升级 PASS（修 1 后）**：beacon 布局指纹+kind 钉死、
   guardian-only（经工厂）、proxy 作实现拒（升级与出生）、
   克隆 vault/launcher 可自部署但绑定期望地址在组件侧
   （17C，B 片）+ vault 工厂只服务配对 launcher。
4. **外部调用 PASS（修 5 后）**：vault 读数限气+returndatasize
   精确（14A）、launcher 读数同规（本片）、return-bomb/烧气
   quote 与 launcher 角色 getter 不砖刹车（atk10/14/18）、
   重入全入口 mutex（atk claim/refund/contributor/launch/
   cancel/hook-quote）、quote/launcher 恶意返回（true-noop/
   partial/extra-debit/false-on-success 按余额增量判，atk10）、
   ERC20 非标准返回不砖真实转账。残留披露：token
   transfer/approve 本体与 Portal 调用不限气（资产/受信 hub
   本身，烧气只回滚不丢权利）；beacon 对 guardian 自选实现的
   getter 不限气（自伤面）；proxy fallback returndata 拷贝
   （实现 description 有界）。
5. **时间 PASS**：挑战期 claimStart 前拒、==claimStart 可领；
   deadline == 可领、> 拒；close >deadline；veto <claimStart；
   emergency ≥claimStart；cancel/contribute/launch
   <saleDeadline；refund 取消或 ≥saleDeadline；pending
   accept ≤expiry。chainNow 锚（atk14）；claim 工具头龄闸
   fail-closed+广播前复查+双 RPC（16B+本片 RPC2 头龄）；
   deploy swap deadline 取链上时间（14C）；本地时钟只参与
   头龄比较（偏斜 fail-closed + 显式覆盖）与锁陈旧判定。
6. **事件 PASS**：VaultInitialized/LauncherInitialized 可重构
   初始角色配置（meta 仅哈希、原文链上 getter）；RevenueSynced
   （delta>0）/RevenueShortfall/SyncSkipped；EpochOpened 全参/
   Vetoed/Closed/EmergencyClosed 带 returned；Claimed 按 epoch
   计数可重构 claimedCount（ephemeral 刻意不入日志，隐私）；
   轮换 proposed/cancelled/rotated；launcher Contributed/
   Launched/Refunded/Cancelled/ContributorClaimed/
   HubAllowanceCleared；工厂 Created+轮换；beacon Upgraded。
7. **入口全覆盖**：见下表。未测项本片补 atk18（views/getters/
   recipient guards/clearHubAllowance/错模式贡献/工厂 cancel
   无 pending/beacon 直调 upgradeTo/launchers 拒 plain BNB）。
8. **deploy.py PASS（修 14 后）**：checkpoint pending 先于广播、
   archive 不覆盖、损坏 fail-closed、中断恢复靠 pending 阻断+
   resume 旧脚本已封死、盐零值/7777 校验、operator 预检
   （≠creator/guardian/portal/quote/router 且与钥匙文件一致）、
   严格 JSON、面额选档至地板。
9. **claim_epoch.py PASS（修 15 后）**：EIP-712 digest 本地复算
   +RPC 交叉（不盲签）、头龄闸、双 RPC 高度/root/头龄、dust
   标记闸（native+quote/tax ERC20、stealth 与 ephemeral 双查、
   fail-closed）、stealth/ephemeral 新鲜度、严格 JSON、pending
   锁+pending 记录闸、并发锁 pid 核对。
10. **builder PASS（修 11 后）**：一人一叶（holder/ephemeral
    双去重）、簇剔除 ≥3 fresh 同 funder、不可领叶硬拒（预编译/
    reserved/vault/holder/funder）、reserved 清单入输出与
    inputHash、inputHash 全字段规范化（地址形式/金额形式/
    顺序无关，test_bug15+self-test）。
11. **verify PASS（修 9/12/13 后）**：叶数界在 Merkle 前、
    重复键/NaN/深嵌套/超大文件拒、zip 重复/穿越/CRC/炸弹/
    尾随/symlink 全拒。
12. **依赖与构建**：foundry.toml solc 0.8.26 钉死、evm cancun、
    optimizer 200、via_ir、fuzz seed 0x13+runs 256、libs=[]
    无外部 Solidity 依赖；forge 1.5.1-stable 见 README；
    Python 依赖版本钉在 README（web3 8.0.0 等）；zip 校验器
    仅 Node 内置模块。离线全套实跑见下。

## 入口函数覆盖表（external/public，含 public getter 抽查）

VeilVault：initialize✓ sync✓ openEpoch✓ vetoEpoch✓ closeEpoch✓
emergencyCloseEpoch✓ claim✓ rotateOperator✓ rotateGuardian✓
cancelGuardianRotation✓ acceptGuardian✓ isStandardDenomination✓
minDenomination✓ domainSeparator✓(atk18) claimDigest✓
nullifierOf✓(atk18) leafOf✓ initialized✓(atk18) veilKind✓(atk18)
chainNow✓ veilStorageLayout✓(atk18) description✓ vaultUISchema✓
receive✓(atk18)；public 状态 getter 抽查 atk18+既有。
VeilLauncher：initialize✓ contribute✓ contributeQuote✓ launch✓
cancel✓ refund✓ refundTo✓ contributorAllocation✓
claimContributor✓ claimContributorTo✓(atk18) clearHubAllowance✓
(atk18) rotateGuardian✓ cancelGuardianRotation✓(atk18)
acceptGuardian✓ poolQuoteAmount/creatorBuyAmount✓(atk18)
initialized/veilKind/veilStorageLayout✓(atk18) description✓；
无 receive/fallback（plain BNB 拒，atk18）。
VeilLauncherFactory：newLauncher✓ quoteCreationFee✓
factorySpecVersion✓ launcherDataSchema✓ rotateGuardian✓
cancelGuardianRotation✓(atk18) acceptGuardian✓
upgradeVaultImplementation✓ upgradeLauncherImplementation✓。
VeilVaultFactory：newVault✓ isQuoteTokenSupported✓
factorySpecVersion✓ vaultDataSchema✓ tokenCreationPolicies✓
rotateGuardian✓ cancelGuardianRotation✓(atk18) acceptGuardian✓
upgradeVaultImplementation✓。
VeilBeacon：upgradeTo✓（非 owner 直调拒 atk18）implementation/
owner/expectedKind/expectedLayout getter✓(atk18)。
VeilBeaconProxy：constructor init 强制+验✓ fallback✓ receive✓
beacon getter✓(atk18)。

## 实证数字

- 离线：test_bug15 PASS、test_bug16 PASS、test_deploy_interrupt
  PASS、test_bug17 本地+repo 布局 18/18（开工 7/18）、
  test_bug_final_a_offchain 48/48（本地+repo）、
  verify_datahash --self-test 10/10。
- forge：本地 ~/.foundry/bin 有 forge **1.11.0**（README/PC 口径
  1.5.1-stable，母窗 PC 须以 1.5.1 复跑定版数字）。
  `forge test --no-match-contract VeilFork`：**119 PASS + 0 FAIL
  + 0 SKIP**（15 基础 + 104 攻击者含 atk18 新增 10；v16 基线
  plain 109 PASS+1 SKIP）。fork 测试未跑（需 RPC+新盐，母窗
  PC 全流程跑）；plain 口径应为 119 PASS + 1 SKIP。
  首跑 atk18 有 5 FAIL，均为测试写法问题（expectRevert 不捕
  CREATE、参数求值调用吃掉 expectRevert、ERC20 quote 目标未过
  创建地板），已改 try/catch+预计算+目标 1600 后全过——合约
  修复本身首跑即生效（其余 114 全过）。

## 残留披露（不修，理由入账）

- operator/guardian 轮换到 pool 地址：vault 不知 pool，operator
  失效可由 guardian 再轮换、pending guardian 永不 accept 可
  cancel——无砖死，不加跨合约读数。
- 工厂 guardian 轮换不传播既有 launcher/vault（快照语义，
  atk12 documented）；轮换到曾 claim 地址只影响未来 vault，
  guardian 自选。
- launcher/vault 内滞留资产：force-send BNB、误转 tax token、
  contributor 舍入 dust、Portal 少花 quote 残余——无 sweep
  是刻意（sweep 权即盗窃面），金额有界已披露。
- ephemeral 跨 epoch 复用：链上 claimed 注册表拒已领，未领
  复用靠 builder reserved 清单+operator 纪律。
- 链上 v16/线上仓为修前版；本片修复（含 17B/17C 重落地）
  随下一全流程部署+推送+重打包，材料数字（测试数）由母窗
  汇总更新。假名非匿名/operator 知映射/16 叶 4bit 降档保持。
