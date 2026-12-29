# BUG-HUNT-FINAL — 一次性全覆盖终审（2026-12-29，用户令「一直查一直有问题 能不能一次性解决好」）

两片并行：A 合约/脚本/工具（BUG-HUNT-FINAL-A.md，12/12 项）、B 组件/材料/隐私/复现（BUG-HUNT-FINAL-B.md，7/7 项）。主清单逐项结果见两片报告。

## 结果
- 真问题：A 片 16 组（合约 8 + 工具/脚本 8）+ B 片组件/App/材料多处，全部先实证 FAIL 后修完回归。
- 头条：17B/17C 工具修复曾被同步旧版覆盖丢失（test_bug17 实跑 7/18），已按规格重做+加强，仓布局实跑 18/18；教训：同步后须在目标布局实跑。
- 回归终值：PC forge 1.5.1 全套 121 PASS+0 FAIL+0 SKIP（含 live fork，15+105 攻击者+1 fork）；离线 test_bug15/16/17/deploy_interrupt/final_a 全 PASS（final_a 新增 48/48）；组件 check/e2e blocking0/package/verify+drift PASS，vault zip 27,368B sha256 7c165170…、launcher zip 5,117B 0080e51d…；claim dry-run 终审版对 v16 挑战期内 revert 如实。
- 残留披露（有界不修，理由入 A 片报告末节）：pool 轮换、工厂轮换不传播、滞留资产无 sweep、ephemeral 跨 epoch 复用靠 reserved 清单。

## 版本结论
链上 v16（Vault 0xf79eA49D96e22267Abb90C72501d14A9e7a5a417，0/16 面额 2.0）与线上仓为终审修前版（组件 zip 已含 B 片修复并绑 v16；合约/脚本修复未部署）。终审修复构成 v17 候选——这是终审后最后一版候选，之后只剩提交件（preview link / X 发帖 / HackQuest 提交），不再有「下一轮继续查」。v17 全流程等用户批。
