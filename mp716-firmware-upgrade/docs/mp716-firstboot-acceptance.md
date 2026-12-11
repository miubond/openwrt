# 首启（first-boot）验收 — UNVERIFIED 模板

自研首装自研栈后须通过 `mp716-bootstrap` / uci-defaults 幂等完成：

- [ ] LAN 管理可达（IP/桥/DHCP）
- [ ] SSH（LAN）与 Web 原生后台
- [ ] 不继承完整原厂 overlay（仅白名单字段）
- [ ] Factory 分区只读完整（MAC/校准）
- [ ] Agent / VPN 在基础网络就绪后启动，失败不无限重启
- [ ] 健康检查与 build ID 落盘
- [ ] 网络管控未恢复时不擅自放开受限转发

断电重复执行 uci-defaults 不得损坏系统（幂等）。

证据：串口日志 + `collect-device-state.ps1` + 配置文件哈希。