const std = @import("std");
const monitoring = @import("monitoring.zig");
const i18n = @import("../core/i18n.zig");

/// 规范 §9 第 14 条 / §13：脱敏诊断报告导出（所有磁盘/内存序列号均脱敏为仅后 4 位，绝不导出完整序列号）。
/// 输出语言自动跟随当前全局 `i18n` 语言设置（支持简体中文 / English / 日本語）。
pub fn buildSanitizedDiagnosticsReport(
    allocator: std.mem.Allocator,
    tel: *const monitoring.SharedTelemetry,
    is_admin: bool,
    is_portable: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    // 1. 报告头与运行环境（权限级别、安装/便携模式）
    try w.print("# {s}\n", .{i18n.trSlice(
        "WinHardware Monitor 脱敏诊断报告",
        "WinHardware Monitor Sanitized Diagnostics Report",
        "WinHardware Monitor 匿名化診断レポート",
    )});
    try w.print("{s}: {d}\n", .{ i18n.trSlice("生成时间 (UTC ms)", "Generated (UTC ms)", "生成日時 (UTC ms)"), std.time.milliTimestamp() });
    try w.print("{s}: {s}\n", .{ i18n.trSlice("运行权限", "Privilege", "実行権限"), if (is_admin) "Administrator" else "Standard User" });
    try w.print("{s}: {s}\n\n", .{ i18n.trSlice("部署模式", "Deployment", "配置モード"), if (is_portable) "Portable" else "Installed" });

    // 2. 系统、CPU、内存与主板 SMBIOS（内存条序列号已脱敏）
    try w.print("## {s}\n", .{i18n.trSlice("系统与 CPU / 内存", "System, CPU & Memory", "システム・CPU・メモリ")});
    if (tel.has_system_sample) {
        try w.print("CPU: {s} ({d} {s}, Base {d} MHz)\n", .{
            tel.system.cpuNameSlice(),
            tel.system.logical_cores,
            i18n.trSlice("逻辑核心", "Logical Cores", "論理コア"),
            tel.system.base_clock_mhz,
        });
        try w.print("{s}: {d} s\n", .{ i18n.trSlice("运行时间", "Uptime", "稼働時間"), tel.system.uptime_seconds });
        try w.print("{s}: {d} / {d} MB\n", .{
            i18n.trSlice("内存", "Memory", "メモリ"),
            tel.system.mem_used_bytes / (1024 * 1024),
            tel.system.mem_total_bytes / (1024 * 1024),
        });
        if (tel.system.smbios_info.available) {
            try w.print("{s}: {s} {s} ({s})\n", .{
                i18n.trSlice("主板", "Motherboard", "マザーボード"),
                tel.system.smbios_info.boardManufacturer(),
                tel.system.smbios_info.boardProduct(),
                tel.system.smbios_info.boardVersion(),
            });
            for (tel.system.smbios_info.dimms[0..tel.system.smbios_info.dimm_count]) |d| {
                try w.print("  DIMM [{s}]: {s} {d}MB @{d}MHz SN={s}\n", .{
                    d.slotSlice(),
                    d.memoryTypeName(),
                    d.size_mb,
                    d.effectiveSpeedMhz(),
                    d.serialMaskedSlice(),
                });
            }
        }
    }

    try w.print("\n## GPU\n", .{});
    for (tel.gpu.slice(), 0..) |g, i| {
        try w.print("GPU #{d}: {s} | Temp={?d:.1}C ({s}) | Power={?d:.1}W | Fan={?d}RPM\n", .{
            i,
            g.nameSlice(),
            g.temp_c,
            g.temp_source,
            g.power_watts,
            g.fan_rpm,
        });
    }

    try w.print("\n## {s}\n", .{i18n.trSlice(
        "物理磁盘与健康规则（序列号已脱敏）",
        "Physical Disks & Health Rules (Serials Masked)",
        "物理ディスク・健康ルール（シリアル番号マスク済）",
    )});
    for (tel.disk_states[0..tel.disk_count]) |ds| {
        var mb: [160]u8 = undefined;
        const model = ds.device.modelDisplay(&mb);
        try w.print("Disk {d}: {s} | Bus={s} | SN={s} | StableID={s} | Health={s} | Temp={?d}C\n", .{
            ds.device.drive_index,
            model,
            ds.device.bus_type.name(),
            ds.device.serialMaskedSlice(),
            ds.device.stable_id.slice(),
            ds.assessment.overall.labelZh(),
            ds.effectiveTempC(),
        });
        for (ds.assessment.slice()) |h| {
            try w.print("  - [{s}] {s}\n", .{ h.rule_id, h.evidenceSlice() });
        }
    }

    return out.toOwnedSlice(allocator);
}

fn writeHtmlEscaped(w: anytype, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(ch),
        }
    }
}

fn healthBadgeClass(level: @import("../core/sensor.zig").HealthLevel) []const u8 {
    return switch (level) {
        .normal => "badge-ok",
        .caution => "badge-caution",
        .warning => "badge-warn",
        .critical => "badge-crit",
        .unknown => "badge-unk",
    };
}

/// 生成 100% 本地自包含、零网络依赖、支持 `@media print` 一键打印/另存为 PDF 的整机硬件健康体检报告 (HTML)。
/// 严格遵守红线 #1/#2/#3/#7：不编造缺失传感器、不合成假健康百分比、全部序列号脱敏仅留后 4 位、零外部 CDN/字体请求。
pub fn buildHtmlHealthReport(
    allocator: std.mem.Allocator,
    tel: *const monitoring.SharedTelemetry,
    is_admin: bool,
    is_portable: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const w = out.writer(allocator);

    // 统计各磁盘真实健康分布（绝不虚构健康百分比）
    var n_ok: usize = 0;
    var n_caution: usize = 0;
    var n_warn: usize = 0;
    var n_crit: usize = 0;
    var n_unk: usize = 0;
    for (tel.disk_states[0..tel.disk_count]) |ds| {
        switch (ds.assessment.overall) {
            .normal => n_ok += 1,
            .caution => n_caution += 1,
            .warning => n_warn += 1,
            .critical => n_crit += 1,
            .unknown => n_unk += 1,
        }
    }

    const overall_cls: []const u8 = if (n_crit > 0 or tel.active_alert_count > 0)
        "verdict-crit"
    else if (n_warn > 0 or n_caution > 0)
        "verdict-caution"
    else if (n_ok > 0)
        "verdict-ok"
    else
        "verdict-unk";

    const overall_title: []const u8 = if (n_crit > 0 or tel.active_alert_count > 0)
        i18n.trSlice("检测到严重风险或活跃告警 — 请立即核查并备份数据", "Critical Risk or Active Alerts — Verify & Backup Immediately", "重大リスクまたはアラート検出 — 直ちに確認・バックアップしてください")
    else if (n_warn > 0 or n_caution > 0)
        i18n.trSlice("存在需关注的硬件项 — 建议查看下方规则依据", "Attention Needed — Review Triggered Rules Below", "要注意項目あり — 下部のルール根拠を確認してください")
    else if (n_ok > 0)
        i18n.trSlice("整机核心状态良好 — 已检出磁盘均符合正常规则", "System Status Good — Verified Disks Pass Health Rules", "システム状態良好 — 検証済みディスクは正常基準内")
    else
        i18n.trSlice("部分硬件信息受限或未知 — 详见下方采集状态", "Hardware Status Partial / Unknown — See Acquisition Matrix", "一部ハードウェア情報が制限または不明 — 取得状況を確認");

    try w.writeAll(
        \\<!DOCTYPE html>
        \\<html lang="zh-CN">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<title>WinHardware Monitor — Hardware Health Report</title>
        \\<style>
        \\  :root{--bg:#0b1220;--card:#111b2e;--border:#1f2e47;--fg:#e8eef8;--muted:#93a6c2;--accent:#38bdf8;--ok:#22c55e;--caution:#f59e0b;--warn:#f97316;--crit:#ef4444;--unk:#64748b;}
        \\  *{box-sizing:border-box}
        \\  body{margin:0;padding:28px 20px;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei UI","Noto Sans CJK SC",sans-serif;background:var(--bg);color:var(--fg);line-height:1.55;}
        \\  .wrap{max-width:980px;margin:0 auto;}
        \\  .hero{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:16px;padding:22px 24px;border-radius:14px;background:linear-gradient(135deg,#0f1d36,#172b4d);border:1px solid #264069;margin-bottom:18px;}
        \\  .hero h1{margin:0 0 4px 0;font-size:22px;letter-spacing:.3px;}
        \\  .hero .sub{color:var(--muted);font-size:13px;}
        \\  .print-btn{background:var(--accent);color:#061321;border:none;padding:10px 18px;border-radius:9px;font-weight:700;font-size:13.5px;cursor:pointer;}
        \\  .print-btn:hover{filter:brightness(1.08);}
        \\  .verdict{padding:16px 20px;border-radius:12px;margin-bottom:18px;border-left:5px solid var(--unk);background:var(--card);border-top:1px solid var(--border);border-right:1px solid var(--border);border-bottom:1px solid var(--border);}
        \\  .verdict-ok{border-left-color:var(--ok);}
        \\  .verdict-caution{border-left-color:var(--caution);}
        \\  .verdict-crit{border-left-color:var(--crit);}
        \\  .verdict-unk{border-left-color:var(--unk);}
        \\  .verdict-title{font-size:16px;font-weight:700;margin-bottom:4px;}
        \\  .verdict-sub{font-size:13px;color:var(--muted);}
        \\  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:12px;margin-bottom:18px;}
        \\  .card{background:var(--card);border:1px solid var(--border);border-radius:12px;padding:16px 18px;margin-bottom:16px;}
        \\  .kpi{background:var(--card);border:1px solid var(--border);border-radius:12px;padding:14px 16px;}
        \\  .kpi .lbl{font-size:12px;color:var(--muted);margin-bottom:6px;}
        \\  .kpi .val{font-size:20px;font-weight:700;color:var(--fg);}
        \\  .kpi .meta{font-size:12px;color:var(--muted);margin-top:4px;word-break:break-word;}
        \\  h2{margin:0 0 12px 0;font-size:15.5px;color:#dbeafe;border-bottom:1px solid var(--border);padding-bottom:8px;}
        \\  table{width:100%;border-collapse:collapse;font-size:13px;}
        \\  th,td{text-align:left;padding:9px 10px;border-bottom:1px solid var(--border);vertical-align:top;}
        \\  th{color:var(--muted);font-weight:600;font-size:12px;}
        \\  .badge{display:inline-block;padding:2px 9px;border-radius:999px;font-size:11.5px;font-weight:700;}
        \\  .badge-ok{background:rgba(34,197,94,.16);color:#4ade80;border:1px solid rgba(34,197,94,.35);}
        \\  .badge-caution{background:rgba(245,158,11,.16);color:#fbbf24;border:1px solid rgba(245,158,11,.35);}
        \\  .badge-warn{background:rgba(249,115,22,.16);color:#fb923c;border:1px solid rgba(249,115,22,.35);}
        \\  .badge-crit{background:rgba(239,68,68,.18);color:#f87171;border:1px solid rgba(239,68,68,.4);}
        \\  .badge-unk{background:rgba(100,116,139,.18);color:#cbd5e1;border:1px solid rgba(100,116,139,.35);}
        \\  .rules{margin:6px 0 0 0;padding-left:18px;font-size:12px;color:var(--muted);}
        \\  .foot{text-align:center;font-size:12px;color:var(--muted);margin-top:20px;padding-top:12px;border-top:1px solid var(--border);}
        \\  @media print{
        \\    body{background:#fff;color:#111827;padding:0;}
        \\    .hero{background:#f1f5f9;border-color:#cbd5e1;color:#0f172a;}
        \\    .hero .sub,.verdict-sub,.kpi .lbl,.kpi .meta,th,.rules,.foot{color:#475569;}
        \\    .card,.kpi,.verdict{background:#fff;border-color:#cbd5e1;break-inside:avoid;}
        \\    h2{color:#0f172a;border-color:#cbd5e1;}
        \\    th,td{border-color:#e2e8f0;}
        \\    .print-btn{display:none;}
        \\    .badge-ok{color:#15803d;background:#dcfce7;border-color:#86efac;}
        \\    .badge-caution{color:#b45309;background:#fef3c7;border-color:#fcd34d;}
        \\    .badge-warn{color:#c2410c;background:#ffedd5;border-color:#fdba74;}
        \\    .badge-crit{color:#b91c1c;background:#fee2e2;border-color:#fca5a5;}
        \\    .badge-unk{color:#334155;background:#f1f5f9;border-color:#cbd5e1;}
        \\  }
        \\</style>
        \\</head>
        \\<body><div class="wrap">
        \\
    );

    // Hero Header
    try w.print(
        \\<div class="hero"><div><h1>WinHardware Monitor — {s}</h1>
        \\<div class="sub">{s}: {d} &nbsp;•&nbsp; {s}: {s} &nbsp;•&nbsp; {s}: {s} &nbsp;•&nbsp; {s}</div></div>
        \\<button class="print-btn" onclick="window.print()">{s}</button></div>
        \\
    , .{
        i18n.trSlice("硬件健康体检报告", "Hardware Health Report", "ハードウェア健康診断レポート"),
        i18n.trSlice("生成时间戳 (UTC ms)", "Timestamp (UTC ms)", "生成時刻 (UTC ms)"),
        std.time.milliTimestamp(),
        i18n.trSlice("权限", "Privilege", "権限"),
        if (is_admin) "Administrator" else "Standard User",
        i18n.trSlice("部署", "Mode", "モード"),
        if (is_portable) "Portable" else "Installed",
        i18n.trSlice("100% 本地脱敏报告（序列号已隐藏）", "100% Local Sanitized (Serials Masked)", "100% ローカル匿名化済"),
        i18n.trSlice("打印 / 另存为 PDF", "Print / Save as PDF", "印刷 / PDF として保存"),
    });

    // Verdict Banner
    try w.print(
        \\<div class="verdict {s}"><div class="verdict-title">{s}</div>
        \\<div class="verdict-sub">{s}: {d} ({s} {d} / {s} {d} / {s} {d} / {s} {d} / {s} {d}) &nbsp;•&nbsp; {s}: {d} &nbsp;•&nbsp; {s}</div></div>
        \\
    , .{
        overall_cls,
        overall_title,
        i18n.trSlice("物理磁盘总计", "Physical Disks", "物理ディスク計"),
        tel.disk_count,
        i18n.trSlice("正常", "Healthy", "正常"),
        n_ok,
        i18n.trSlice("注意", "Caution", "注意"),
        n_caution,
        i18n.trSlice("警告", "Warning", "警告"),
        n_warn,
        i18n.trSlice("严重", "Critical", "危険"),
        n_crit,
        i18n.trSlice("未知", "Unknown", "不明"),
        n_unk,
        i18n.trSlice("当前活跃告警", "Active Alerts", "アクティブアラート"),
        tel.active_alert_count,
        i18n.trSlice("注：本报告严格遵循规则证据，绝不合成虚构百分比；SMART 正常不代表硬盘不会突发故障。", "Note: Rule-based evidence only (no synthetic health %); normal SMART cannot guarantee against sudden failure.", "注：根拠ルールのみ表示（偽のパーセント合成なし）。定期バックアップを推奨します。"),
    });

    // KPI Cards Grid
    try w.writeAll("<div class=\"grid\">");
    // CPU Card
    try w.writeAll("<div class=\"kpi\"><div class=\"lbl\">CPU</div><div class=\"val\">");
    if (tel.has_system_sample and tel.system.cpu_usage_pct != null) {
        try w.print("{d:.1}%", .{tel.system.cpu_usage_pct.?});
    } else {
        try w.writeAll("N/A");
    }
    if (tel.extension.connected and tel.extension.cpu_package_temp_c != null) {
        try w.print(" &nbsp;|&nbsp; {d:.1}°C", .{tel.extension.cpu_package_temp_c.?});
    }
    try w.writeAll("</div><div class=\"meta\">");
    if (tel.has_system_sample) {
        try writeHtmlEscaped(w, tel.system.cpuNameSlice());
        try w.print(" ({d} {s})", .{ tel.system.logical_cores, i18n.trSlice("线程", "Threads", "スレッド") });
    } else {
        try w.writeAll("N/A");
    }
    try w.writeAll("</div></div>");

    // Memory Card
    try w.writeAll("<div class=\"kpi\"><div class=\"lbl\">");
    try w.writeAll(i18n.trSlice("内存 RAM", "Memory RAM", "メモリ RAM"));
    try w.writeAll("</div><div class=\"val\">");
    if (tel.has_system_sample and tel.system.mem_load_pct != null) {
        try w.print("{d:.1}%", .{tel.system.mem_load_pct.?});
    } else {
        try w.writeAll("N/A");
    }
    try w.writeAll("</div><div class=\"meta\">");
    if (tel.has_system_sample) {
        try w.print("{d:.1} / {d:.1} GB", .{
            @as(f64, @floatFromInt(tel.system.mem_used_bytes)) / (1024.0 * 1024.0 * 1024.0),
            @as(f64, @floatFromInt(tel.system.mem_total_bytes)) / (1024.0 * 1024.0 * 1024.0),
        });
        if (tel.system.smbios_info.primaryMemorySpeedMhz()) |spd| {
            try w.print(" • {d} MHz", .{spd});
        }
    } else {
        try w.writeAll("N/A");
    }
    try w.writeAll("</div></div>");

    // GPU Card
    try w.writeAll("<div class=\"kpi\"><div class=\"lbl\">GPU</div><div class=\"val\">");
    if (tel.has_gpu_sample and tel.gpu.count > 0) {
        const g0 = &tel.gpu.gpus[0];
        if (g0.temp_c) |tc| {
            try w.print("{d:.1}°C", .{tc});
        } else {
            try w.writeAll("N/A");
        }
        if (g0.power_watts) |pw| {
            try w.print(" &nbsp;|&nbsp; {d:.1}W", .{pw});
        }
        try w.writeAll("</div><div class=\"meta\">");
        try writeHtmlEscaped(w, g0.nameSlice());
    } else {
        try w.writeAll("N/A</div><div class=\"meta\">");
        try w.writeAll(i18n.trSlice("未检出 GPU 传感器", "No GPU sensor detected", "GPU センサー未検出"));
    }
    try w.writeAll("</div></div>");

    // Motherboard / Uptime Card
    try w.writeAll("<div class=\"kpi\"><div class=\"lbl\">");
    try w.writeAll(i18n.trSlice("主板与系统运行时间", "Motherboard & Uptime", "マザーボード・稼働時間"));
    try w.writeAll("</div><div class=\"val\">");
    if (tel.has_system_sample) {
        try w.print("{d}h {d}m", .{ tel.system.uptime_seconds / 3600, (tel.system.uptime_seconds % 3600) / 60 });
        try w.writeAll("</div><div class=\"meta\">");
        if (tel.system.smbios_info.available) {
            try writeHtmlEscaped(w, tel.system.smbios_info.boardManufacturer());
            try w.writeByte(' ');
            try writeHtmlEscaped(w, tel.system.smbios_info.boardProduct());
        } else {
            try w.writeAll("SMBIOS N/A");
        }
    } else {
        try w.writeAll("N/A</div><div class=\"meta\">N/A");
    }
    try w.writeAll("</div></div></div>\n");

    // Physical Disks & SMART Rules Table
    try w.print("<div class=\"card\"><h2>{s}</h2>\n", .{i18n.trSlice(
        "物理磁盘健康与 21 条规则审计表（序列号已脱敏）",
        "Physical Disks & 21-Rule SMART Audit (Serials Masked)",
        "物理ディスク健康状態・21ルール監査（シリアル匿名化済）",
    )});
    if (tel.disk_count == 0) {
        try w.print("<p style=\"color:var(--muted)\">{s}</p>", .{i18n.trSlice("尚未枚举到物理磁盘或权限受限。", "No physical disks enumerated yet.", "物理ディスクが検出されていません。")});
    } else {
        try w.print(
            "<table><thead><tr><th>#</th><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th></tr></thead><tbody>\n",
            .{
                i18n.trSlice("型号 / 脱敏序列号", "Model / Masked SN", "モデル / シリアル"),
                i18n.trSlice("接口", "Bus", "接続"),
                i18n.trSlice("容量", "Size", "容量"),
                i18n.trSlice("温度", "Temp", "温度"),
                i18n.trSlice("通电时间", "Power-On", "通電時間"),
                i18n.trSlice("健康结论与规则证据", "Health & Rule Evidence", "健康判定・ルール根拠"),
            },
        );
        for (tel.disk_states[0..tel.disk_count]) |ds| {
            var mb: [160]u8 = undefined;
            const model = ds.device.modelDisplay(&mb);
            try w.print("<tr><td>Disk {d}</td><td><strong>", .{ds.device.drive_index});
            try writeHtmlEscaped(w, model);
            try w.writeAll("</strong><div style=\"font-size:11.5px;color:var(--muted)\">SN: ");
            try writeHtmlEscaped(w, ds.device.serialMaskedSlice());
            try w.writeAll(" • FW: ");
            try writeHtmlEscaped(w, ds.device.firmwareSlice());
            try w.writeAll("</div></td><td>");
            try writeHtmlEscaped(w, ds.device.bus_type.name());
            try w.writeAll("</td><td>");
            if (ds.device.capacity_bytes) |cap| {
                const gb = @as(f64, @floatFromInt(cap)) / (1000.0 * 1000.0 * 1000.0);
                if (gb >= 1000.0) {
                    try w.print("{d:.2} TB", .{gb / 1000.0});
                } else {
                    try w.print("{d:.0} GB", .{gb});
                }
            } else {
                try w.writeAll("N/A");
            }
            try w.writeAll("</td><td>");
            if (ds.effectiveTempC()) |tc| {
                try w.print("{d}°C", .{tc});
            } else {
                try w.writeAll("N/A");
            }
            try w.writeAll("</td><td>");
            if (ds.effectivePowerOnHours()) |poh| {
                try w.print("{d} h", .{poh});
            } else {
                try w.writeAll("N/A");
            }
            try w.print("</td><td><span class=\"badge {s}\">", .{healthBadgeClass(ds.assessment.overall)});
            try writeHtmlEscaped(w, ds.assessment.overall.labelZh());
            try w.writeAll("</span>");
            const hits = ds.assessment.slice();
            if (hits.len > 0) {
                try w.writeAll("<ul class=\"rules\">");
                for (hits) |h| {
                    try w.writeAll("<li><code>");
                    try writeHtmlEscaped(w, h.rule_id);
                    try w.writeAll("</code>: ");
                    try writeHtmlEscaped(w, h.evidenceSlice());
                    try w.writeAll("</li>");
                }
                try w.writeAll("</ul>");
            } else if (ds.device.support.isUnsupported()) {
                try w.writeAll("<div style=\"font-size:11.5px;color:var(--muted);margin-top:4px\">");
                try writeHtmlEscaped(w, ds.device.support.labelZh());
                try w.writeAll("</div>");
            }
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table>\n");
    }
    try w.writeAll("</div>\n");

    // Memory DIMMs Table (if SMBIOS available)
    if (tel.has_system_sample and tel.system.smbios_info.available and tel.system.smbios_info.dimm_count > 0) {
        try w.print("<div class=\"card\"><h2>{s}</h2><table><thead><tr><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th></tr></thead><tbody>\n", .{
            i18n.trSlice("物理内存插槽明细 (SMBIOS Type 17)", "Memory DIMMs (SMBIOS Type 17)", "物理メモリ詳細 (SMBIOS Type 17)"),
            i18n.trSlice("插槽", "Slot", "スロット"),
            i18n.trSlice("类型", "Type", "種別"),
            i18n.trSlice("容量", "Capacity", "容量"),
            i18n.trSlice("频率", "Speed", "速度"),
            i18n.trSlice("脱敏序列号", "Masked SN", "シリアル"),
        });
        for (tel.system.smbios_info.dimms[0..tel.system.smbios_info.dimm_count]) |d| {
            try w.writeAll("<tr><td>");
            try writeHtmlEscaped(w, d.slotSlice());
            try w.writeAll("</td><td>");
            try writeHtmlEscaped(w, d.memoryTypeName());
            try w.print("</td><td>{d} MB</td><td>{d} MHz</td><td>", .{ d.size_mb, d.effectiveSpeedMhz() });
            try writeHtmlEscaped(w, d.serialMaskedSlice());
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n");
    }

    // Recent Benchmark History Table (if any)
    if (tel.bench_history_count > 0) {
        try w.print("<div class=\"card\"><h2>{s}</h2><table><thead><tr><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th><th>{s}</th></tr></thead><tbody>\n", .{
            i18n.trSlice("最近硬件基准测试记录", "Recent Hardware Benchmark History", "直近のベンチマーク履歴"),
            i18n.trSlice("测试项", "Test", "テスト項目"),
            i18n.trSlice("结论", "Outcome", "結果"),
            i18n.trSlice("主成绩", "Primary", "主スコア"),
            i18n.trSlice("附加指标", "Secondary", "補助指標"),
            i18n.trSlice("峰值温度", "Peak Temp", "ピーク温度"),
        });
        for (tel.bench_history[0..tel.bench_history_count]) |rec| {
            try w.writeAll("<tr><td>");
            try writeHtmlEscaped(w, rec.testKindSlice());
            try w.writeAll("</td><td>");
            try writeHtmlEscaped(w, rec.outcomeSlice());
            try w.writeAll("</td><td>");
            try writeHtmlEscaped(w, rec.primarySlice());
            try w.writeAll("</td><td>");
            try writeHtmlEscaped(w, rec.secondarySlice());
            try w.writeAll("</td><td>");
            if (rec.peak_temp_c) |pt| {
                try w.print("{d:.1}°C", .{pt});
            } else {
                try w.writeAll("N/A");
            }
            try w.writeAll("</td></tr>\n");
        }
        try w.writeAll("</tbody></table></div>\n");
    }

    try w.print(
        "<div class=\"foot\">Generated by <strong>WinHardware Monitor V2.2</strong> (Apache-2.0) &nbsp;•&nbsp; {s}</div></div></body></html>\n",
        .{i18n.trSlice("完全离线生成，零网络上传，可直接在浏览器中按 Ctrl+P 打印或另存为 PDF。", "100% offline, zero telemetry upload. Press Ctrl+P in browser to print or save as PDF.", "完全オフライン生成。ブラウザで Ctrl+P から印刷または PDF 保存できます。")},
    );

    return out.toOwnedSlice(allocator);
}

test "buildSanitizedDiagnosticsReport masks raw serial numbers" {
    var tel = monitoring.SharedTelemetry{};
    tel.disk_count = 1;
    const raw_sn = "SECRET12349988";
    @memcpy(tel.disk_states[0].device.serial_raw[0..raw_sn.len], raw_sn);
    tel.disk_states[0].device.serial_raw_len = raw_sn.len;
    const masked = "****9988";
    @memcpy(tel.disk_states[0].device.serial_masked[0..masked.len], masked);
    tel.disk_states[0].device.serial_masked_len = masked.len;

    const report = try buildSanitizedDiagnosticsReport(std.testing.allocator, &tel, false, true);
    defer std.testing.allocator.free(report);

    try std.testing.expect(std.mem.indexOf(u8, report, "****9988") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "SECRET12349988") == null);
}

test "buildHtmlHealthReport generates self-contained printable HTML and masks serials" {
    var tel = monitoring.SharedTelemetry{};
    tel.disk_count = 1;
    const raw_sn = "TOPSECRET7766";
    @memcpy(tel.disk_states[0].device.serial_raw[0..raw_sn.len], raw_sn);
    tel.disk_states[0].device.serial_raw_len = raw_sn.len;
    const masked = "****7766";
    @memcpy(tel.disk_states[0].device.serial_masked[0..masked.len], masked);
    tel.disk_states[0].device.serial_masked_len = masked.len;
    tel.disk_states[0].assessment.overall = .normal;

    const html = try buildHtmlHealthReport(std.testing.allocator, &tel, true, false);
    defer std.testing.allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<!DOCTYPE html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "@media print") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "****7766") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "TOPSECRET7766") == null);
    // Zero external network URLs
    try std.testing.expect(std.mem.indexOf(u8, html, "http://") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "https://") == null);
}
