# Comma 架构导览

LikeC4 模型只陈述当前代码、持久化约束和直接测试支持的事实；目标态与历史方案不进入模型。产品词汇见 [`PRODUCT_MODEL.md`](PRODUCT_MODEL.md)，领域实体见 [`DOMAIN_CONCEPTS.md`](DOMAIN_CONCEPTS.md)。

```sh
pnpm install
pnpm architecture            # 交互式浏览
pnpm architecture:validate   # 重建清单与实现链接并校验模型（相关代码变化后运行）
pnpm architecture:build      # 离线 HTML/PNG，输出到 .preview/（不提交）
pnpm architecture:inventory  # 单独重建 generated/（不提交）
```

LikeC4 校验只检查模型结构，不证明产品语义：语义收敛须由独立架构评审读生产代码和直接测试确认。发布迁移遵循 [systems/AGENTS.md](../../systems/AGENTS.md#release-convergence-and-migrations)。
目标设计见 [实时看屏操控协议 RFD](live-control-rfd.md)。
