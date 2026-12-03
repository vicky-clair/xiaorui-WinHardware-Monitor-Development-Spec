const std = @import("std");
const builtin = @import("builtin");
const win32 = @import("../../providers/windows/win32.zig");
const sensor = @import("../../core/sensor.zig");
const i18n = @import("../../core/i18n.zig");

/// ATA SMART 采集、解析与电源状态保护（规范 §2.5.1 / §2.5.3 / §2.5.4）。
/// 1. 读取 SMART 前必须先执行 CHECK POWER MODE (0xE5)，处于 Standby/Sleep 时默认跳过，绝不唤醒休眠硬盘。
/// 2. 严禁发送任何写入、自检、固件更新或 USB 桥接厂商私有命令（仅支持标准 IOCTL_ATA_PASS_THROUGH 与标准 T10 SAT）。
pub const MAX_ATA_ATTRS = 30;

pub const AtaAttribute = struct {
    id: u8 = 0,
    flags: u16 = 0,
    current: u8 = 0,
    worst: u8 = 0,
    threshold: u8 = 0,
    raw_bytes: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
    has_threshold: bool = false,

    /// Flags bit 0: 1 = Pre-fail, 0 = Old-age
    pub fn isPrefail(self: AtaAttribute) bool {
        return (self.flags & 0x0001) != 0;
    }

    pub fn rawU48(self: AtaAttribute) u64 {
        var v: u64 = 0;
        for (0..6) |i| {
            v |= @as(u64, self.raw_bytes[i]) << @intCast(i * 8);
        }
        return v;
    }

    pub fn rawLow16(self: AtaAttribute) u16 {
        return @as(u16, self.raw_bytes[0]) | (@as(u16, self.raw_bytes[1]) << 8);
    }

    pub fn knownNameZh(id: u8) []const u8 {
        return switch (id) {
            0x01 => i18n.trSlice("读取错误率", "Read Error Rate", "リードエラーレート"),
            0x03 => i18n.trSlice("主轴起转时间", "Spin-Up Time", "スピンアップ時間"),
            0x05 => i18n.trSlice("重映射扇区计数", "Reallocated Sectors Count", "代替処理済のセクタ数"),
            0x07 => i18n.trSlice("寻道错误率", "Seek Error Rate", "シークエラーレート"),
            0x09 => i18n.trSlice("累计通电时间", "Power-On Hours", "使用時間"),
            0x0A => i18n.trSlice("起转重试计数", "Spin Retry Count", "スピンアップ再試行回数"),
            0x0C => i18n.trSlice("通电次数", "Power Cycle Count", "電源投入回数"),
            0xAB => i18n.trSlice("编程失败计数", "Program Fail Count", "プログラム失敗回数"),
            0xAC => i18n.trSlice("擦除失败计数", "Erase Fail Count", "消去失敗回数"),
            0xAD => i18n.trSlice("磨损均衡计数", "Wear Leveling Count", "ウェアレベリング回数"),
            0xB1 => i18n.trSlice("磨损差值", "Wear Range Delta", "摩耗範囲デルタ"),
            0xB4 => i18n.trSlice("未使用保留块计数", "Unused Reserved Block Count", "未使用予備ブロック数"),
            0xB8 => i18n.trSlice("端到端数据路径错误", "End-to-End Error", "エンドツーエンドエラー"),
            0xBB => i18n.trSlice("报告不可校正错误", "Reported Uncorrectable Errors", "回復不能エラー数"),
            0xBC => i18n.trSlice("命令超时", "Command Timeout", "コマンドタイムアウト"),
            0xBE => i18n.trSlice("气流温度", "Airflow Temperature", "エアフロー温度"),
            0xC1 => i18n.trSlice("磁头加载/卸载次数", "Load/Unload Cycle Count", "ロード/アンロード回数"),
            0xC2 => i18n.trSlice("磁盘温度", "Temperature", "温度"),
            0xC4 => i18n.trSlice("重映射事件计数", "Reallocation Event Count", "代替処理保留イベント数"),
            0xC5 => i18n.trSlice("当前待处理扇区", "Current Pending Sector Count", "代替処理保留中のセクタ数"),
            0xC6 => i18n.trSlice("离线不可校正扇区", "Offline Uncorrectable Sector Count", "回復不能セクタ数"),
            0xC7 => i18n.trSlice("接口 CRC 传输错误", "UltraDMA CRC Error Count", "UltraDMA CRC エラー数"),
            0xE7 => i18n.trSlice("SSD 剩余寿命", "SSD Life Left", "SSD 残り寿命"),
            0xE9 => i18n.trSlice("介质磨损指标", "Media Wearout Indicator", "メディア消耗度"),
            0xF1 => i18n.trSlice("累计写入 LBA", "Total LBAs Written", "総書込量 (LBA)"),
            0xF2 => i18n.trSlice("累计读取 LBA", "Total LBAs Read", "総読込量 (LBA)"),
            else => i18n.trSlice("未知属性", "Unknown Attribute", "不明な属性"),
        };
    }
};

pub const AtaSmartData = struct {
    status: sensor.SensorStatus = .unknown,
    error_code: ?u32 = null,
    collected_utc_ms: i64 = 0,

    // SMART RETURN STATUS (0xDA): true 表示硬盘自身报告阈值超限
    smart_status_failed: bool = false,
    smart_status_checked: bool = false,

    // 原始 512B 数据页保留以供追溯
    raw_data_page: [512]u8 = std.mem.zeroes([512]u8),
    has_raw_data: bool = false,

    attrs: [MAX_ATA_ATTRS]AtaAttribute = [_]AtaAttribute{.{}} ** MAX_ATA_ATTRS,
    attr_count: usize = 0,

    pub fn findAttr(self: *const AtaSmartData, id: u8) ?AtaAttribute {
        for (self.attrs[0..self.attr_count]) |a| {
            if (a.id == id) return a;
        }
        return null;
    }

    pub fn temperatureCelsius(self: *const AtaSmartData) ?i32 {
        if (self.findAttr(0xC2)) |a| {
            if (a.raw_bytes[0] != 0) {
                const c: i32 = @as(i8, @bitCast(a.raw_bytes[0]));
                if (c >= -20 and c <= 120) return c;
            }
        }
        if (self.findAttr(0xBE)) |a| {
            if (a.raw_bytes[0] != 0) {
                const c: i32 = @as(i8, @bitCast(a.raw_bytes[0]));
                if (c >= -20 and c <= 120) return c;
            }
        }
        return null;
    }

    pub fn powerOnHours(self: *const AtaSmartData) ?u64 {
        if (self.findAttr(0x09)) |a| {
            // 仅取低 32 位避免部分厂商高 16 位夹带分钟/毫秒造成误解
            return std.mem.readInt(u32, a.raw_bytes[0..4], .little);
        }
        return null;
    }
};

/// 纯解析函数：解析 512 字节 ATA SMART READ DATA 页与可选 512 字节 THRESHOLDS 页
pub fn parseAtaSmartPages(data_page: *const [512]u8, threshold_page: ?*const [512]u8) AtaSmartData {
    var out = AtaSmartData{
        .status = .ok,
        .collected_utc_ms = std.time.milliTimestamp(),
        .raw_data_page = data_page.*,
        .has_raw_data = true,
    };

    var thr_map: [256]u8 = std.mem.zeroes([256]u8);
    var thr_present: [256]bool = [_]bool{false} ** 256;
    if (threshold_page) |tp| {
        for (0..30) |i| {
            const off = 2 + i * 12;
            const id = tp[off];
            if (id != 0) {
                thr_map[id] = tp[off + 1];
                thr_present[id] = true;
            }
        }
    }

    // 30 个属性条目从偏移 2 开始，每条 12 字节
    for (0..30) |i| {
        const off = 2 + i * 12;
        const id = data_page[off];
        if (id == 0) continue;

        var attr = AtaAttribute{
            .id = id,
            .flags = std.mem.readInt(u16, data_page[off + 1 ..][0..2], .little),
            .current = data_page[off + 3],
            .worst = data_page[off + 4],
            .threshold = if (thr_present[id]) thr_map[id] else 0,
            .has_threshold = thr_present[id],
        };
        @memcpy(&attr.raw_bytes, data_page[off + 5 .. off + 11]);

        if (out.attr_count < MAX_ATA_ATTRS) {
            out.attrs[out.attr_count] = attr;
            out.attr_count += 1;
        }
    }

    return out;
}

pub const PowerMode = enum {
    active_or_idle,
    standby_or_sleep,
    unknown,
};

/// 规范 §2.5.4：发送 ATA CHECK POWER MODE (0xE5)，避免唤醒休眠磁盘
pub fn checkAtaPowerMode(handle: win32.HANDLE) PowerMode {
    var ata = std.mem.zeroes(win32.ATA_PASS_THROUGH_EX);
    ata.Length = @sizeOf(win32.ATA_PASS_THROUGH_EX);
    ata.AtaFlags = win32.ATA_FLAGS_DRDY_REQUIRED;
    ata.TimeOutValue = 5;
    ata.CurrentTaskFile[6] = 0xE5; // CHECK POWER MODE

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(
        handle,
        win32.IOCTL_ATA_PASS_THROUGH,
        &ata,
        @sizeOf(win32.ATA_PASS_THROUGH_EX),
        &ata,
        @sizeOf(win32.ATA_PASS_THROUGH_EX),
        &ret,
        null,
    ) == 0) {
        return .unknown;
    }

    const sector_count = ata.CurrentTaskFile[1];
    return switch (sector_count) {
        0x00, 0x40, 0x41 => .standby_or_sleep,
        0x80, 0xFF => .active_or_idle,
        else => .unknown,
    };
}

/// 读取 SATA/ATA 或 USB SAT 磁盘 SMART 数据（含电源保护、权限区分与标准 T10 SAT 透传）
/// 严禁发送任何 USB 桥接芯片厂商私有命令（仅支持标准 IOCTL_ATA_PASS_THROUGH 与标准 T10 SAT 0x85）。
pub fn readAtaSmart(drive_index: u32, allow_wake_standby: bool) AtaSmartData {
    return readAtaSmartWithMode(drive_index, allow_wake_standby, false);
}

pub fn readAtaSmartWithMode(drive_index: u32, allow_wake_standby: bool, prefer_sat: bool) AtaSmartData {
    if (builtin.os.tag == .linux) {
        return @import("../../providers/linux/storage.zig").readLinuxAtaSmart(drive_index, allow_wake_standby);
    }
    var path_utf8: [64]u8 = undefined;
    const path_slice = std.fmt.bufPrint(&path_utf8, "\\\\.\\PhysicalDrive{d}", .{drive_index}) catch {
        return .{ .status = .transient_error };
    };
    var path_w: [65]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&path_w, path_slice) catch {
        return .{ .status = .transient_error };
    };
    path_w[wlen] = 0;

    // ATA/SAT pass-through 需要读写句柄（普通用户报 ERROR_ACCESS_DENIED = 5）
    const handle = win32.CreateFileW(
        @ptrCast(&path_w),
        win32.GENERIC_READ | win32.GENERIC_WRITE,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (handle == win32.INVALID_HANDLE_VALUE) {
        const err = win32.GetLastError();
        return .{
            .status = if (err == 5) .access_denied else if (err == 2) .device_removed else .transient_error,
            .error_code = err,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }
    defer _ = win32.CloseHandle(handle);

    if (prefer_sat) {
        const sat_res = readSmartViaSat(handle, allow_wake_standby);
        if (sat_res.status == .ok or sat_res.status == .device_standby) return sat_res;
        // 若 SAT 失败再尝试标准 ATA（部分 eSATA/桥接驱动直接支持）
        const ata_res = readSmartViaAta(handle, allow_wake_standby);
        if (ata_res.status == .ok or ata_res.status == .device_standby) return ata_res;
        return sat_res;
    } else {
        const ata_res = readSmartViaAta(handle, allow_wake_standby);
        if (ata_res.status == .ok or ata_res.status == .device_standby) return ata_res;
        // 老旧 SATA / Intel RST 单盘驱动常原生支持微软经典只读 SMART_RCV_DRIVE_DATA (0x0007C088)
        const legacy_res = readSmartViaLegacyIoctl(handle, drive_index, allow_wake_standby);
        if (legacy_res.status == .ok or legacy_res.status == .device_standby) return legacy_res;
        // SATA 走 StorPort / SCSI miniport 时尝试标准 T10 SAT 回退
        const sat_res = readSmartViaSat(handle, allow_wake_standby);
        if (sat_res.status == .ok or sat_res.status == .device_standby) return sat_res;
        return ata_res;
    }
}

/// 针对 Windows 下 BusType == RAID（常见于 Dell/HP/Lenovo 默认开启 Intel RST "RAID On" 模式的独立单盘）的安全只读透传链：
/// 依次尝试：1) 标准 IOCTL_ATA_PASS_THROUGH → 2) 经典 SMART_RCV_DRIVE_DATA → 3) 标准 T10 SAT → 4) 行业公开只读 Intel RST CSMI (ScsiN:)；
/// 全程严格只读 + 0xE5 休眠防唤醒 + 序列号/型号强匹配防串盘；若为不支持透传的硬件 RAID 阵列则返回 .unsupported（诚实标“未知”）。
pub fn readRaidPassthroughSmart(
    drive_index: u32,
    expected_serial: []const u8,
    expected_model: []const u8,
    allow_wake_standby: bool,
) AtaSmartData {
    if (builtin.os.tag != .windows) {
        return .{ .status = .unsupported, .collected_utc_ms = std.time.milliTimestamp() };
    }

    // 路径 1~3：先通过 PhysicalDriveN 尝试标准只读 ATA / SMART_RCV_DRIVE_DATA / SAT
    const direct = readAtaSmartWithMode(drive_index, allow_wake_standby, false);
    if (direct.status == .ok or direct.status == .device_standby) {
        return direct;
    }

    // 路径 4：通过 \\.\Scsi0:..\\.\Scsi7: 发送行业公开只读 CSMI (CC_CSMI_SAS_GET_PHY_INFO + CC_CSMI_SAS_STP_PASSTHRU)
    // 先发 IDENTIFY (0xEC) 核对序列号/型号匹配本盘后再读 SMART，绝不串盘、绝不写入
    const csmi = readSmartViaCsmi(expected_serial, expected_model, allow_wake_standby);
    if (csmi.status == .ok or csmi.status == .device_standby) {
        return csmi;
    }

    // 若普通用户权限不足（err=5），如实返回 .access_denied 引导用户以管理员重启
    if (direct.status == .access_denied or csmi.status == .access_denied) {
        return .{
            .status = .access_denied,
            .error_code = 5,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }

    return .{
        .status = .unsupported,
        .error_code = direct.error_code orelse csmi.error_code,
        .collected_utc_ms = std.time.milliTimestamp(),
    };
}

/// 通过微软经典只读 IOCTL SMART_RCV_DRIVE_DATA (0x0007C088) 读取 ATA SMART 页（兼容老旧 SATA 与 Intel RST iaStor 驱动）
fn readSmartViaLegacyIoctl(handle: win32.HANDLE, drive_index: u32, allow_wake_standby: bool) AtaSmartData {
    if (!allow_wake_standby) {
        if (checkAtaPowerMode(handle) == .standby_or_sleep) {
            return .{
                .status = .device_standby,
                .collected_utc_ms = std.time.milliTimestamp(),
            };
        }
    }

    var data_page: [512]u8 = std.mem.zeroes([512]u8);
    const read_err = legacySmartReadPage(handle, drive_index, 0xD0, &data_page);
    if (read_err != 0) {
        return .{
            .status = if (read_err == 1 or read_err == 50) .unsupported else .transient_error,
            .error_code = read_err,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }

    var thr_page: [512]u8 = std.mem.zeroes([512]u8);
    const has_thr = (legacySmartReadPage(handle, drive_index, 0xD1, &thr_page) == 0);
    var parsed = parseAtaSmartPages(&data_page, if (has_thr) &thr_page else null);
    if (parsed.attr_count == 0) {
        return .{
            .status = .unsupported,
            .error_code = 50,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }

    // 通过经典 SMART_SEND_DRIVE_COMMAND (0x0007C084) 检查 SMART RETURN STATUS (0xDA)
    var in_st = win32.SENDCMDINPARAMS{
        .cBufferSize = 0,
        .bDriveNumber = @intCast(drive_index & 0xFF),
        .irDriveRegs = .{
            .bFeaturesReg = 0xDA,
            .bCylLowReg = 0x4F,
            .bCylHighReg = 0xC2,
            .bDriveHeadReg = 0xA0,
            .bCommandReg = 0xB0,
        },
    };
    var out_st: [32]u8 = std.mem.zeroes([32]u8);
    var ret_st: win32.DWORD = 0;
    if (win32.DeviceIoControl(
        handle,
        win32.SMART_SEND_DRIVE_COMMAND,
        &in_st,
        @sizeOf(win32.SENDCMDINPARAMS) - 1,
        &out_st,
        out_st.len,
        &ret_st,
        null,
    ) != 0 and ret_st >= 21) {
        parsed.smart_status_checked = true;
        // 输出缓冲区 offset 16 为 IDEREGS 返回值：bCylLowReg=offset 19, bCylHighReg=offset 20
        parsed.smart_status_failed = (out_st[19] == 0xF4 and out_st[20] == 0x2C);
    }

    return parsed;
}

fn legacySmartReadPage(handle: win32.HANDLE, drive_index: u32, feature: u8, out_512: *[512]u8) win32.DWORD {
    var in_params = win32.SENDCMDINPARAMS{
        .cBufferSize = 512,
        .bDriveNumber = @intCast(drive_index & 0xFF),
        .irDriveRegs = .{
            .bFeaturesReg = feature,
            .bSectorCountReg = 1,
            .bSectorNumberReg = 1,
            .bCylLowReg = 0x4F,
            .bCylHighReg = 0xC2,
            .bDriveHeadReg = 0xA0,
            .bCommandReg = 0xB0,
        },
    };
    var out_params = win32.SENDCMDOUTPARAMS_512{};
    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(
        handle,
        win32.SMART_RCV_DRIVE_DATA,
        &in_params,
        @sizeOf(win32.SENDCMDINPARAMS) - 1,
        &out_params,
        @sizeOf(win32.SENDCMDOUTPARAMS_512),
        &ret,
        null,
    ) == 0) {
        return win32.GetLastError();
    }
    if (out_params.DriverStatus.bDriverError != 0) {
        return 50;
    }
    @memcpy(out_512, &out_params.bBuffer);
    return 0;
}

/// 构造标准 SATA Host-to-Device Register FIS (Type 0x27, 20 字节)，供公开 CSMI STP 透传使用
pub fn buildH2dRegisterFis(feature: u8, sector_count: u8, lba_mid: u8, lba_high: u8, command: u8) [20]u8 {
    var fis: [20]u8 = std.mem.zeroes([20]u8);
    fis[0] = 0x27; // Register H2D FIS
    fis[1] = 0x80; // C=1 (Command register update)
    fis[2] = command;
    fis[3] = feature;
    fis[4] = 0x00; // LBA Low
    fis[5] = lba_mid;
    fis[6] = lba_high;
    fis[7] = 0xA0; // Device
    fis[12] = sector_count;
    return fis;
}

/// 解码 ATA IDENTIFY (0xEC) 512 字节页中的字节交换 ASCII 字段（每 16 位字高字节在前）
pub fn decodeAtaWordString(identify_512: *const [512]u8, word_start: usize, word_count: usize, out: []u8) []const u8 {
    const byte_start = word_start * 2;
    const byte_len = word_count * 2;
    if (byte_start + byte_len > 512) return "";
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < byte_len and n + 1 < out.len) : (i += 2) {
        out[n] = identify_512[byte_start + i + 1];
        out[n + 1] = identify_512[byte_start + i];
        n += 2;
    }
    return std.mem.trim(u8, out[0..n], " \t\r\n\x00");
}

/// 比较 CSMI IDENTIFY 得到的序列号/型号与目标 PhysicalDrive 是否属于同一块物理硬盘（忽略空白与大小写）
pub fn matchesDiskIdentity(
    id_serial: []const u8,
    id_model: []const u8,
    expected_serial: []const u8,
    expected_model: []const u8,
) bool {
    const exp_sn = std.mem.trim(u8, expected_serial, " \t\r\n\x00");
    const got_sn = std.mem.trim(u8, id_serial, " \t\r\n\x00");
    if (exp_sn.len >= 4 and got_sn.len >= 4) {
        if (std.ascii.eqlIgnoreCase(exp_sn, got_sn)) return true;
        // 兼容部分驱动对序列号做空格或字节序裁剪，允许后缀/包含精确匹配（至少 6 字符）
        if (exp_sn.len >= 6 and std.ascii.indexOfIgnoreCase(got_sn, exp_sn) != null) return true;
        if (got_sn.len >= 6 and std.ascii.indexOfIgnoreCase(exp_sn, got_sn) != null) return true;
        return false;
    }
    const exp_m = std.mem.trim(u8, expected_model, " \t\r\n\x00");
    const got_m = std.mem.trim(u8, id_model, " \t\r\n\x00");
    if (exp_m.len >= 4 and got_m.len >= 4) {
        return std.ascii.indexOfIgnoreCase(got_m, exp_m) != null or std.ascii.indexOfIgnoreCase(exp_m, got_m) != null;
    }
    return false;
}

/// 通过行业公开只读 CSMI 协议枚举 \\.\Scsi0:..\\.\Scsi7: 控制器 PHY，定位匹配本盘的 SATA PHY 并读取 SMART
fn readSmartViaCsmi(expected_serial: []const u8, expected_model: []const u8, allow_wake_standby: bool) AtaSmartData {
    var saw_access_denied = false;
    var scsi_idx: u32 = 0;
    while (scsi_idx < 8) : (scsi_idx += 1) {
        var path_utf8: [32]u8 = undefined;
        const path_slice = std.fmt.bufPrint(&path_utf8, "\\\\.\\Scsi{d}:", .{scsi_idx}) catch continue;
        var path_w: [33]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&path_w, path_slice) catch continue;
        path_w[wlen] = 0;

        const h = win32.CreateFileW(
            @ptrCast(&path_w),
            win32.GENERIC_READ | win32.GENERIC_WRITE,
            win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
            null,
            win32.OPEN_EXISTING,
            0,
            null,
        );
        if (h == win32.INVALID_HANDLE_VALUE) {
            if (win32.GetLastError() == 5) saw_access_denied = true;
            continue;
        }
        defer _ = win32.CloseHandle(h);

        var phy_buf = win32.CSMI_SAS_PHY_INFO_BUFFER{};
        phy_buf.IoctlHeader.HeaderLength = @sizeOf(win32.SRB_IO_CONTROL);
        @memcpy(&phy_buf.IoctlHeader.Signature, "CSMISAS\x00");
        phy_buf.IoctlHeader.Timeout = 5;
        phy_buf.IoctlHeader.ControlCode = win32.CC_CSMI_SAS_GET_PHY_INFO;
        phy_buf.IoctlHeader.Length = @sizeOf(win32.CSMI_SAS_PHY_INFO);

        var ret: win32.DWORD = 0;
        if (win32.DeviceIoControl(
            h,
            win32.IOCTL_SCSI_MINIPORT,
            &phy_buf,
            @sizeOf(win32.CSMI_SAS_PHY_INFO_BUFFER),
            &phy_buf,
            @sizeOf(win32.CSMI_SAS_PHY_INFO_BUFFER),
            &ret,
            null,
        ) == 0) {
            continue;
        }
        if (phy_buf.IoctlHeader.ReturnCode != 0) continue;

        const phy_count = @min(@as(usize, phy_buf.Information.bNumberOfPhys), 32);
        for (0..phy_count) |pi| {
            const phy = &phy_buf.Information.Phy[pi];
            const proto = phy.Attached.bTargetPortProtocol;
            if ((proto & (win32.CSMI_SAS_PROTOCOL_SATA | win32.CSMI_SAS_PROTOCOL_STP)) == 0) continue;

            // 先发只读 IDENTIFY DEVICE (0xEC) 核对硬盘序列号与型号，杜绝串盘
            var id_page: [512]u8 = std.mem.zeroes([512]u8);
            if (!csmiStpRead512(h, phy, buildH2dRegisterFis(0x00, 0x00, 0x00, 0x00, 0xEC), &id_page)) continue;

            var sn_buf: [32]u8 = undefined;
            var mod_buf: [64]u8 = undefined;
            const got_sn = decodeAtaWordString(&id_page, 10, 10, &sn_buf);
            const got_mod = decodeAtaWordString(&id_page, 27, 20, &mod_buf);
            if (!matchesDiskIdentity(got_sn, got_mod, expected_serial, expected_model)) continue;

            // 命中目标盘！若不允许唤醒休眠盘，先发 CHECK POWER MODE (0xE5)
            if (!allow_wake_standby) {
                if (csmiCheckPowerMode(h, phy) == .standby_or_sleep) {
                    return .{
                        .status = .device_standby,
                        .collected_utc_ms = std.time.milliTimestamp(),
                    };
                }
            }

            // 读取 512 字节 SMART READ DATA (0xB0 / 0xD0) 与 THRESHOLDS (0xB0 / 0xD1)
            var data_page: [512]u8 = std.mem.zeroes([512]u8);
            if (!csmiStpRead512(h, phy, buildH2dRegisterFis(0xD0, 1, 0x4F, 0xC2, 0xB0), &data_page)) continue;

            var thr_page: [512]u8 = std.mem.zeroes([512]u8);
            const has_thr = csmiStpRead512(h, phy, buildH2dRegisterFis(0xD1, 1, 0x4F, 0xC2, 0xB0), &thr_page);
            var parsed = parseAtaSmartPages(&data_page, if (has_thr) &thr_page else null);
            if (parsed.attr_count == 0) continue;

            // 可选查询 SMART RETURN STATUS (0xB0 / 0xDA)
            var st_fis: [20]u8 = std.mem.zeroes([20]u8);
            if (csmiStpNonData(h, phy, buildH2dRegisterFis(0xDA, 0, 0x4F, 0xC2, 0xB0), &st_fis)) {
                parsed.smart_status_checked = true;
                parsed.smart_status_failed = (st_fis[5] == 0xF4 and st_fis[6] == 0x2C);
            }
            return parsed;
        }
    }

    return .{
        .status = if (saw_access_denied) .access_denied else .unsupported,
        .error_code = if (saw_access_denied) 5 else 50,
        .collected_utc_ms = std.time.milliTimestamp(),
    };
}

fn csmiStpRead512(handle: win32.HANDLE, phy: *const win32.CSMI_SAS_PHY_ENTITY, fis: [20]u8, out_512: *[512]u8) bool {
    var req = win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512{};
    req.IoctlHeader.HeaderLength = @sizeOf(win32.SRB_IO_CONTROL);
    @memcpy(&req.IoctlHeader.Signature, "CSMISAS\x00");
    req.IoctlHeader.Timeout = 5;
    req.IoctlHeader.ControlCode = win32.CC_CSMI_SAS_STP_PASSTHRU;
    req.IoctlHeader.Length = @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512) - @sizeOf(win32.SRB_IO_CONTROL);
    req.Parameters.bPhyIdentifier = phy.Identify.bPhyIdentifier;
    req.Parameters.bPortIdentifier = phy.bPortIdentifier;
    req.Parameters.bConnectionRate = 0; // Negotiated
    req.Parameters.bDestinationSASAddress = phy.Attached.bSasAddress;
    req.Parameters.bCommandFIS = fis;
    req.Parameters.uFlags = win32.CSMI_SAS_STP_READ | win32.CSMI_SAS_STP_PIO;
    req.Parameters.uDataLength = 512;

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(
        handle,
        win32.IOCTL_SCSI_MINIPORT,
        &req,
        @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512),
        &req,
        @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512),
        &ret,
        null,
    ) == 0) {
        return false;
    }
    if (req.IoctlHeader.ReturnCode != 0 or req.Status.bConnectionStatus != 0) return false;
    @memcpy(out_512, &req.bDataBuffer);
    return true;
}

fn csmiStpNonData(handle: win32.HANDLE, phy: *const win32.CSMI_SAS_PHY_ENTITY, fis: [20]u8, out_status_fis: *[20]u8) bool {
    var req = win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512{};
    req.IoctlHeader.HeaderLength = @sizeOf(win32.SRB_IO_CONTROL);
    @memcpy(&req.IoctlHeader.Signature, "CSMISAS\x00");
    req.IoctlHeader.Timeout = 5;
    req.IoctlHeader.ControlCode = win32.CC_CSMI_SAS_STP_PASSTHRU;
    req.IoctlHeader.Length = @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512) - @sizeOf(win32.SRB_IO_CONTROL);
    req.Parameters.bPhyIdentifier = phy.Identify.bPhyIdentifier;
    req.Parameters.bPortIdentifier = phy.bPortIdentifier;
    req.Parameters.bConnectionRate = 0;
    req.Parameters.bDestinationSASAddress = phy.Attached.bSasAddress;
    req.Parameters.bCommandFIS = fis;
    req.Parameters.uFlags = win32.CSMI_SAS_STP_UNSPECIFIED;
    req.Parameters.uDataLength = 0;

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(
        handle,
        win32.IOCTL_SCSI_MINIPORT,
        &req,
        @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512),
        &req,
        @sizeOf(win32.CSMI_SAS_STP_PASSTHRU_BUFFER_512),
        &ret,
        null,
    ) == 0) {
        return false;
    }
    if (req.IoctlHeader.ReturnCode != 0 or req.Status.bConnectionStatus != 0) return false;
    out_status_fis.* = req.Status.bStatusFIS;
    return true;
}

fn csmiCheckPowerMode(handle: win32.HANDLE, phy: *const win32.CSMI_SAS_PHY_ENTITY) PowerMode {
    var st_fis: [20]u8 = std.mem.zeroes([20]u8);
    if (!csmiStpNonData(handle, phy, buildH2dRegisterFis(0x00, 0x00, 0x00, 0x00, 0xE5), &st_fis)) {
        return .unknown;
    }
    return switch (st_fis[12]) {
        0x00, 0x40, 0x41 => .standby_or_sleep,
        0x80, 0xFF => .active_or_idle,
        else => .unknown,
    };
}

fn readSmartViaAta(handle: win32.HANDLE, allow_wake_standby: bool) AtaSmartData {
    // 1. 磁盘电源状态保护（默认不唤醒休眠磁盘）
    if (!allow_wake_standby) {
        if (checkAtaPowerMode(handle) == .standby_or_sleep) {
            return .{
                .status = .device_standby,
                .collected_utc_ms = std.time.milliTimestamp(),
            };
        }
    }

    // 2. SMART READ DATA (0xB0 / Feature 0xD0)
    var data_page: [512]u8 = undefined;
    const read_err = ataSmartReadPage(handle, 0xD0, &data_page);
    if (read_err != 0) {
        return .{
            .status = if (read_err == 1 or read_err == 50) .unsupported else .transient_error,
            .error_code = read_err,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }

    // 3. SMART READ THRESHOLDS (0xB0 / Feature 0xD1)
    var thr_page: [512]u8 = undefined;
    const has_thr = (ataSmartReadPage(handle, 0xD1, &thr_page) == 0);

    var result = parseAtaSmartPages(&data_page, if (has_thr) &thr_page else null);

    // 4. SMART RETURN STATUS (0xB0 / Feature 0xDA)
    var st = std.mem.zeroes(win32.ATA_PASS_THROUGH_EX);
    st.Length = @sizeOf(win32.ATA_PASS_THROUGH_EX);
    st.AtaFlags = win32.ATA_FLAGS_DRDY_REQUIRED;
    st.TimeOutValue = 5;
    st.CurrentTaskFile[0] = 0xDA; // Feature: SMART RETURN STATUS
    st.CurrentTaskFile[3] = 0x4F; // LBA Mid
    st.CurrentTaskFile[4] = 0xC2; // LBA High
    st.CurrentTaskFile[6] = 0xB0; // Command: SMART
    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(handle, win32.IOCTL_ATA_PASS_THROUGH, &st, @sizeOf(win32.ATA_PASS_THROUGH_EX), &st, @sizeOf(win32.ATA_PASS_THROUGH_EX), &ret, null) != 0) {
        result.smart_status_checked = true;
        result.smart_status_failed = (st.CurrentTaskFile[3] == 0xF4 and st.CurrentTaskFile[4] == 0x2C);
    }

    return result;
}

/// 构造标准 T10 SAT ATA PASS-THROUGH (16) CDB (Opcode 0x85)
pub fn buildSat16Cdb(protocol_field: u8, flags: u8, feature: u8, sector_count: u8, lba_mid: u8, lba_high: u8, command: u8) [16]u8 {
    return .{
        0x85, // ATA PASS-THROUGH (16)
        protocol_field, // (protocol << 1)
        flags, // T_DIR / BYTE_BLOCK / T_LENGTH / CK_COND
        0x00,
        feature,
        0x00,
        sector_count,
        0x00,
        0x00, // LBA Low
        0x00,
        lba_mid,
        0x00,
        lba_high,
        0x00, // Device
        command,
        0x00, // Control
    };
}

const SatRequestBuf = extern struct {
    sptd: win32.SCSI_PASS_THROUGH_DIRECT = .{},
    _align_pad: [8]u8 = std.mem.zeroes([8]u8),
    sense: [64]u8 = std.mem.zeroes([64]u8),
};

/// 标准 T10 SAT CHECK POWER MODE (0xE5)，避免唤醒休眠 USB/SATA 移动硬盘
fn checkSatPowerMode(handle: win32.HANDLE) PowerMode {
    var req = SatRequestBuf{};
    req.sptd.Length = @sizeOf(win32.SCSI_PASS_THROUGH_DIRECT);
    req.sptd.CdbLength = 16;
    req.sptd.SenseInfoLength = @sizeOf(@TypeOf(req.sense));
    req.sptd.DataIn = win32.SCSI_IOCTL_DATA_UNSPECIFIED;
    req.sptd.DataTransferLength = 0;
    req.sptd.TimeOutValue = 5;
    req.sptd.DataBuffer = null;
    req.sptd.SenseInfoOffset = @offsetOf(SatRequestBuf, "sense");
    // Protocol = 3 (Non-data -> 3<<1 = 0x06), CK_COND = 0x20
    req.sptd.Cdb = buildSat16Cdb(0x06, 0x20, 0x00, 0x00, 0x00, 0x00, 0xE5);

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(handle, win32.IOCTL_SCSI_PASS_THROUGH_DIRECT, &req, @sizeOf(SatRequestBuf), &req, @sizeOf(SatRequestBuf), &ret, null) == 0) {
        return .unknown;
    }

    // 解析 ATA Status Return Descriptor (Descriptor format sense: code 0x72/0x73, descriptor type 0x09)
    if (req.sense[0] == 0x72 or req.sense[0] == 0x73) {
        if (req.sense[7] >= 14 and req.sense[8] == 0x09) {
            const sector_count = req.sense[13];
            return switch (sector_count) {
                0x00, 0x40, 0x41 => .standby_or_sleep,
                0x80, 0xFF => .active_or_idle,
                else => .unknown,
            };
        }
    }
    return .unknown;
}

fn satSmartReadPage(handle: win32.HANDLE, feature: u8, out_512: *[512]u8) win32.DWORD {
    var req = SatRequestBuf{};
    req.sptd.Length = @sizeOf(win32.SCSI_PASS_THROUGH_DIRECT);
    req.sptd.CdbLength = 16;
    req.sptd.SenseInfoLength = @sizeOf(@TypeOf(req.sense));
    req.sptd.DataIn = win32.SCSI_IOCTL_DATA_IN;
    req.sptd.DataTransferLength = 512;
    req.sptd.TimeOutValue = 5;
    req.sptd.DataBuffer = out_512;
    req.sptd.SenseInfoOffset = @offsetOf(SatRequestBuf, "sense");
    // Protocol = 4 (PIO Data-In -> 4<<1 = 0x08), Flags = T_DIR(1<<3) | BYTE_BLOCK(1<<2) | T_LENGTH=2 (sector count) = 0x0E
    req.sptd.Cdb = buildSat16Cdb(0x08, 0x0E, feature, 1, 0x4F, 0xC2, 0xB0);

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(handle, win32.IOCTL_SCSI_PASS_THROUGH_DIRECT, &req, @sizeOf(SatRequestBuf), &req, @sizeOf(SatRequestBuf), &ret, null) == 0) {
        return win32.GetLastError();
    }
    if (req.sptd.ScsiStatus != 0 and req.sptd.ScsiStatus != 2) {
        return 50; // ERROR_NOT_SUPPORTED
    }
    return 0;
}

fn readSmartViaSat(handle: win32.HANDLE, allow_wake_standby: bool) AtaSmartData {
    if (!allow_wake_standby) {
        if (checkSatPowerMode(handle) == .standby_or_sleep) {
            return .{
                .status = .device_standby,
                .collected_utc_ms = std.time.milliTimestamp(),
            };
        }
    }

    var data_page: [512]u8 = std.mem.zeroes([512]u8);
    const read_err = satSmartReadPage(handle, 0xD0, &data_page);
    if (read_err != 0) {
        return .{
            .status = if (read_err == 1 or read_err == 50) .unsupported else .transient_error,
            .error_code = read_err,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }

    // 校验返回页至少包含 1 个有效 SMART 属性，避免 USB 桥接返回全零假页
    var thr_page: [512]u8 = std.mem.zeroes([512]u8);
    const has_thr = (satSmartReadPage(handle, 0xD1, &thr_page) == 0);
    const parsed = parseAtaSmartPages(&data_page, if (has_thr) &thr_page else null);
    if (parsed.attr_count == 0) {
        return .{
            .status = .unsupported,
            .error_code = 50,
            .collected_utc_ms = std.time.milliTimestamp(),
        };
    }
    return parsed;
}

fn ataSmartReadPage(handle: win32.HANDLE, feature: u8, out_512: *[512]u8) win32.DWORD {
    const buf_size = @sizeOf(win32.ATA_PASS_THROUGH_EX) + 512;
    var buf: [buf_size]u8 align(8) = std.mem.zeroes([buf_size]u8);
    const ata: *win32.ATA_PASS_THROUGH_EX = @ptrCast(@alignCast(&buf));
    ata.Length = @sizeOf(win32.ATA_PASS_THROUGH_EX);
    ata.AtaFlags = win32.ATA_FLAGS_DRDY_REQUIRED | win32.ATA_FLAGS_DATA_IN;
    ata.DataTransferLength = 512;
    ata.TimeOutValue = 5;
    ata.DataBufferOffset = @sizeOf(win32.ATA_PASS_THROUGH_EX);
    ata.CurrentTaskFile[0] = feature;
    ata.CurrentTaskFile[1] = 1; // Sector count
    ata.CurrentTaskFile[3] = 0x4F; // SMART signature low
    ata.CurrentTaskFile[4] = 0xC2; // SMART signature high
    ata.CurrentTaskFile[6] = 0xB0; // ATA SMART command

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(handle, win32.IOCTL_ATA_PASS_THROUGH, &buf, buf_size, &buf, buf_size, &ret, null) == 0) {
        return win32.GetLastError();
    }
    @memcpy(out_512, buf[@sizeOf(win32.ATA_PASS_THROUGH_EX)..][0..512]);
    return 0;
}

/// V2.0 可选主动 SMART 短自检（ATA SMART EXECUTE OFF-LINE IMMEDIATE, Feature 0xD4, LBA Low 0x01）。
/// 严格遵守 AGENTS.md V2.0 安全边界：仅在用户于界面明确点击二次确认后调用，绝不自动执行！
pub fn triggerAtaShortSelfTest(drive_index: u32) enum { started, access_denied, unsupported, failed } {
    if (builtin.os.tag != .windows) return .unsupported;
    var path_utf8: [64]u8 = undefined;
    const path_slice = std.fmt.bufPrint(&path_utf8, "\\\\.\\PhysicalDrive{d}", .{drive_index}) catch return .failed;
    var path_w: [65]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&path_w, path_slice) catch return .failed;
    path_w[wlen] = 0;

    const handle = win32.CreateFileW(
        @ptrCast(&path_w),
        win32.GENERIC_READ | win32.GENERIC_WRITE,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        null,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (handle == win32.INVALID_HANDLE_VALUE) {
        return if (win32.GetLastError() == 5) .access_denied else .failed;
    }
    defer _ = win32.CloseHandle(handle);

    var ata = std.mem.zeroes(win32.ATA_PASS_THROUGH_EX);
    ata.Length = @sizeOf(win32.ATA_PASS_THROUGH_EX);
    ata.AtaFlags = win32.ATA_FLAGS_DRDY_REQUIRED;
    ata.TimeOutValue = 5;
    ata.CurrentTaskFile[0] = 0xD4; // Feature: EXECUTE OFF-LINE IMMEDIATE
    ata.CurrentTaskFile[2] = 0x01; // LBA Low: Short Self-test routine (captive=off)
    ata.CurrentTaskFile[3] = 0x4F;
    ata.CurrentTaskFile[4] = 0xC2;
    ata.CurrentTaskFile[6] = 0xB0;

    var ret: win32.DWORD = 0;
    if (win32.DeviceIoControl(handle, win32.IOCTL_ATA_PASS_THROUGH, &ata, @sizeOf(win32.ATA_PASS_THROUGH_EX), &ata, @sizeOf(win32.ATA_PASS_THROUGH_EX), &ret, null) == 0) {
        const err = win32.GetLastError();
        return if (err == 1 or err == 50) .unsupported else .failed;
    }
    return .started;
}

test "parseAtaSmartPages extracts Prefail/Old-age flags, Current/Worst/Threshold, and 48-bit raw values" {
    var data: [512]u8 = std.mem.zeroes([512]u8);
    var thrs: [512]u8 = std.mem.zeroes([512]u8);

    // Slot 0: ID 0x05 (Reallocated Sectors), Prefail (flag=0x0033), Current=98, Worst=98, Raw=4
    data[2] = 0x05;
    std.mem.writeInt(u16, data[3..5], 0x0033, .little);
    data[5] = 98;
    data[6] = 98;
    data[7] = 4;
    thrs[2] = 0x05;
    thrs[3] = 36;

    // Slot 1: ID 0xC2 (Temperature), Old-age (flag=0x0022), Current=66, Worst=52, Raw=34°C
    data[14] = 0xC2;
    std.mem.writeInt(u16, data[15..17], 0x0022, .little);
    data[17] = 66;
    data[18] = 52;
    data[19] = 34;

    // Slot 2: ID 0x09 (Power-On Hours), Raw = 12345 hours
    data[26] = 0x09;
    std.mem.writeInt(u16, data[27..29], 0x0032, .little);
    data[29] = 90;
    data[30] = 90;
    std.mem.writeInt(u32, data[31..35], 12345, .little);

    const parsed = parseAtaSmartPages(&data, &thrs);
    try std.testing.expectEqual(@as(usize, 3), parsed.attr_count);

    const a05 = parsed.findAttr(0x05).?;
    try std.testing.expect(a05.isPrefail());
    try std.testing.expectEqual(@as(u8, 98), a05.current);
    try std.testing.expectEqual(@as(u8, 36), a05.threshold);
    try std.testing.expectEqual(@as(u64, 4), a05.rawU48());

    const ac2 = parsed.findAttr(0xC2).?;
    try std.testing.expect(!ac2.isPrefail());
    try std.testing.expectEqual(@as(?i32, 34), parsed.temperatureCelsius());
    try std.testing.expectEqual(@as(?u64, 12345), parsed.powerOnHours());

    // T10 SAT ATA PASS-THROUGH (16) CDB layout check
    const cdb = buildSat16Cdb(0x08, 0x0E, 0xD0, 1, 0x4F, 0xC2, 0xB0);
    try std.testing.expectEqual(@as(u8, 0x85), cdb[0]);
    try std.testing.expectEqual(@as(u8, 0xD0), cdb[4]);
    try std.testing.expectEqual(@as(u8, 0x4F), cdb[10]);
    try std.testing.expectEqual(@as(u8, 0xC2), cdb[12]);
    try std.testing.expectEqual(@as(u8, 0xB0), cdb[14]);

    // CSMI H2D Register FIS & ATA IDENTIFY word-swapped string matching tests
    const fis = buildH2dRegisterFis(0xD0, 1, 0x4F, 0xC2, 0xB0);
    try std.testing.expectEqual(@as(u8, 0x27), fis[0]);
    try std.testing.expectEqual(@as(u8, 0x80), fis[1]);
    try std.testing.expectEqual(@as(u8, 0xB0), fis[2]);
    try std.testing.expectEqual(@as(u8, 0xD0), fis[3]);
    try std.testing.expectEqual(@as(u8, 0x4F), fis[5]);
    try std.testing.expectEqual(@as(u8, 0xC2), fis[6]);
    try std.testing.expectEqual(@as(u8, 0x01), fis[12]);

    var id_page: [512]u8 = std.mem.zeroes([512]u8);
    // Word 10..13: "WG230819" (byte-swapped per ATA spec: 'G','W','3','2','8','0','9','1')
    const swapped_sn = "GW328091            ";
    @memcpy(id_page[20..40], swapped_sn);
    var out_sn: [32]u8 = undefined;
    try std.testing.expectEqualStrings("WG230819", decodeAtaWordString(&id_page, 10, 10, &out_sn));
    try std.testing.expect(matchesDiskIdentity("WG230819", "GLOWAY STK1TS3-S7", "WG230819", "GLOWAY STK1TS3-S7"));
    try std.testing.expect(!matchesDiskIdentity("OTHER999", "OTHER SSD", "WG230819", "GLOWAY STK1TS3-S7"));
}
