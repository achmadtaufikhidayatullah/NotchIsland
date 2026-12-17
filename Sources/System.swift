import AppKit
import Darwin
import SwiftUI

// MARK: - Data

/// Pemakaian satu app (helper/renderer digabung ke app induknya, seperti Monitor Aktivitas per app).
struct AppLoad: Equatable, Identifiable {
    let id: String            // path bundle .app, atau nama proses untuk yang bukan app
    let name: String
    let bundlePath: String?
    /// Persen satu inti CPU (100% = satu inti penuh), sama seperti kolom % CPU di Monitor Aktivitas.
    let cpu: Double
    let memory: UInt64

    var bundleID: String? { bundlePath.flatMap { Bundle(path: $0)?.bundleIdentifier } }
}

enum MemoryPressure: Int, Equatable, Comparable {
    case normal = 1, warning = 2, critical = 4
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Tinggi"
        case .critical: return "Penuh"
        }
    }
    var color: Color {
        switch self {
        case .normal: return Palette.green
        case .warning: return UsageStyle.yellow
        case .critical: return UsageStyle.red
        }
    }
}

struct SystemSnapshot: Equatable {
    var cpu: Double = 0                 // seluruh CPU, 0–100
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    var pressure: MemoryPressure = .normal
    var thermal: ProcessInfo.ThermalState = .nominal
    var diskFree: Int64?
    var diskTotal: Int64?
    var netIn: Double?                  // byte/detik; nil bila belum diukur
    var netOut: Double?
    var topCPU: [AppLoad] = []
    var topMemory: [AppLoad] = []

    var memPercent: Double { memTotal > 0 ? Double(memUsed) / Double(memTotal) * 100 : 0 }
    var diskPercent: Double? {
        guard let free = diskFree, let total = diskTotal, total > 0 else { return nil }
        return Double(total - free) / Double(total) * 100
    }
}

/// Satu peringatan sistem yang ditampilkan sekilas di notch.
struct SystemAlert: Equatable, Identifiable {
    enum Kind: Equatable { case cpu, memory, thermal, disk }
    let id: String
    let kind: Kind
    let critical: Bool
    let app: AppLoad?
    let snapshot: SystemSnapshot

    var symbol: String {
        switch kind {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .thermal: return "thermometer.high"
        case .disk: return "internaldrive"
        }
    }
    var tint: Color { critical ? UsageStyle.red : .orange }

    var title: String {
        switch kind {
        case .cpu: return app?.name ?? "CPU tinggi"
        case .memory: return critical ? "Memori penuh" : "Memori tinggi"
        case .thermal: return "Mac kepanasan"
        case .disk: return "Disk hampir penuh"
        }
    }

    var value: String {
        switch kind {
        case .cpu: return "CPU \(Int((app?.cpu ?? 0).rounded()))%"
        case .memory:
            guard let a = app else { return snapshot.pressure.title }
            return "\(a.name) \(SystemFormat.bytes(a.memory))"
        case .thermal: return critical ? "Kritis" : "Melambat"
        case .disk: return "sisa " + SystemFormat.bytes(UInt64(max(0, snapshot.diskFree ?? 0)))
        }
    }

    /// Teks pendek untuk mode sisi.
    var detail: String {
        switch kind {
        case .cpu: return "Memakai CPU tinggi terus-menerus"
        case .memory: return app.map { "Terboros: \($0.name) \(SystemFormat.bytes($0.memory))" } ?? ""
        case .thermal: return "Kinerja diturunkan untuk mendinginkan Mac"
        case .disk: return value
        }
    }
}

enum SystemFormat {
    static func bytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1_073_741_824
        if gb >= 10 { return "\(Int(gb.rounded())) GB" }
        if gb >= 1 { return String(format: "%.1f GB", gb).replacingOccurrences(of: ".", with: ",") }
        return "\(Int((Double(b) / 1_048_576).rounded())) MB"
    }

    static func rate(_ bps: Double?) -> String {
        guard let bps else { return "–" }
        if bps >= 1_048_576 { return String(format: "%.1f MB/s", bps / 1_048_576).replacingOccurrences(of: ".", with: ",") }
        return "\(Int((bps / 1024).rounded())) KB/s"
    }
}

// MARK: - Pembacaan (dipanggil dari antrean latar, bukan main thread)

/// Membaca statistik lewat API kernel yang ringan (host_statistics, libproc, getifaddrs) —
/// tanpa menjalankan `top`/`ps`, supaya monitornya sendiri tidak ikut memberatkan Mac.
final class SystemSampler {
    private let host = mach_host_self()
    private let timebase: (numer: UInt64, denom: UInt64) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (UInt64(tb.numer), UInt64(tb.denom))
    }()

    private var lastTicks: [UInt64]?
    private var lastProcTime: [pid_t: UInt64] = [:]
    private var lastProcAt: UInt64 = 0
    private var procInfo: [pid_t: (id: String, name: String, bundle: String?)] = [:]
    private var lastNet: (bytesIn: UInt64, bytesOut: UInt64, at: Date)?
    private(set) var disk: (free: Int64, total: Int64)?

    func sample(processes: Bool, network: Bool, disk refreshDisk: Bool) -> SystemSnapshot {
        var s = SystemSnapshot()
        s.cpu = cpuLoad()
        s.memUsed = memoryUsed()
        s.pressure = memoryPressure()
        s.thermal = ProcessInfo.processInfo.thermalState
        if refreshDisk || disk == nil { readDisk() }
        s.diskFree = disk?.free
        s.diskTotal = disk?.total
        if network { (s.netIn, s.netOut) = networkRate() } else { lastNet = nil }
        if processes {
            let apps = appLoads()
            s.topCPU = Array(apps.sorted { $0.cpu > $1.cpu }.prefix(5))
            s.topMemory = Array(apps.sorted { $0.memory > $1.memory }.prefix(5))
        } else {
            lastProcTime.removeAll()
        }
        return s
    }

    private func cpuLoad() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = info.cpu_ticks
        let ticks = [UInt64(t.0), UInt64(t.1), UInt64(t.2), UInt64(t.3)]   // user, system, idle, nice
        defer { lastTicks = ticks }
        guard let prev = lastTicks else { return 0 }
        let d = zip(ticks, prev).map { $0 &- $1 }
        let total = d.reduce(0, +)
        return total > 0 ? Double(total - d[2]) / Double(total) * 100 : 0
    }

    /// "Memori terpakai" versi Monitor Aktivitas: memori app + wired + terkompresi.
    private func memoryUsed() -> UInt64 {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(vm.internal_page_count) - min(UInt64(vm.internal_page_count), UInt64(vm.purgeable_count))
        return (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
    }

    private func memoryPressure() -> MemoryPressure {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return MemoryPressure(rawValue: Int(level)) ?? .normal
    }

    private func readDisk() {
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity {
            disk = (free, Int64(total))
        }
    }

    private func networkRate() -> (Double?, Double?) {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return (nil, nil) }
        defer { freeifaddrs(ifap) }
        var bytesIn: UInt64 = 0, bytesOut: UInt64 = 0
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = p.pointee.ifa_data else { continue }
            // Wi-Fi/Ethernet & seluler saja; VPN (utun) akan menghitung trafik yang sama dua kali.
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            bytesIn += UInt64(d.ifi_ibytes)
            bytesOut += UInt64(d.ifi_obytes)
        }
        let now = Date()
        defer { lastNet = (bytesIn, bytesOut, now) }
        guard let prev = lastNet, bytesIn >= prev.bytesIn, bytesOut >= prev.bytesOut else { return (nil, nil) }
        let dt = now.timeIntervalSince(prev.at)
        guard dt > 0.2 else { return (nil, nil) }
        return (Double(bytesIn - prev.bytesIn) / dt, Double(bytesOut - prev.bytesOut) / dt)
    }

    /// CPU & memori per app. Proses milik pengguna lain (root, sistem) tidak bisa dibaca tanpa
    /// hak admin — dilewati saja; yang penting app milik pengguna yang bisa ditutup.
    private func appLoads() -> [AppLoad] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 32)
        let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        let now = mach_absolute_time()
        let interval = lastProcAt > 0 ? (now - lastProcAt) * timebase.numer / timebase.denom : 0
        lastProcAt = now

        var times: [pid_t: UInt64] = [:]
        var groups: [String: (name: String, bundle: String?, cpu: Double, mem: UInt64)] = [:]
        for pid in pids.prefix(got) where pid > 0 {
            var ri = rusage_info_v2()
            let r = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            guard r == 0 else { continue }
            // Waktu rusage dalam satuan mach (di Apple Silicon ≠ nanodetik).
            let cpuTime = (ri.ri_user_time + ri.ri_system_time) * timebase.numer / timebase.denom
            times[pid] = cpuTime
            guard let info = identify(pid) else { continue }
            var cpu = 0.0
            if interval > 0, let prev = lastProcTime[pid], cpuTime >= prev {
                cpu = Double(cpuTime - prev) / Double(interval) * 100
            }
            var g = groups[info.id] ?? (info.name, info.bundle, 0, 0)
            g.cpu += cpu
            g.mem += ri.ri_phys_footprint
            groups[info.id] = g
        }
        lastProcTime = times
        procInfo = procInfo.filter { times[$0.key] != nil }
        return groups.map { AppLoad(id: $0.key, name: $0.value.name, bundlePath: $0.value.bundle,
                                    cpu: $0.value.cpu, memory: $0.value.mem) }
    }

    /// Proses → app induknya: bundle .app terluar di path executable
    /// (mis. "Google Chrome Helper (Renderer)" → Google Chrome).
    private func identify(_ pid: pid_t) -> (id: String, name: String, bundle: String?)? {
        if let cached = procInfo[pid] { return cached }
        var buf = [CChar](repeating: 0, count: 4096)
        var info: (id: String, name: String, bundle: String?)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = String(cString: buf)
            if let r = path.range(of: ".app/") {
                let bundle = String(path[..<r.lowerBound]) + ".app"
                var name = FileManager.default.displayName(atPath: bundle)
                if name.hasSuffix(".app") { name.removeLast(4) }
                info = (bundle, name, bundle)
            } else {
                let name = (path as NSString).lastPathComponent
                info = (name, name, nil)
            }
        } else {
            guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
            let name = String(cString: buf)
            info = (name, name, nil)
        }
        procInfo[pid] = info
        return info
    }
}

// MARK: - Aturan peringatan

/// Mengubah rangkaian snapshot menjadi peringatan — hanya saat kondisi berubah menjadi buruk,
/// sekali per kejadian (tidak berulang selama kondisinya tetap sama).
final class SystemAlertWatcher {
    var cpuPercent: Double = 90
    var cpuSeconds: TimeInterval = 120
    var diskFreeGB: Double = 10

    private var highSince: [String: Date] = [:]
    private var firedApps = Set<String>()
    private var lastPressure: MemoryPressure?
    private var lastThermal: ProcessInfo.ThermalState?
    private var diskFired = false

    func observe(_ s: SystemSnapshot, now: Date) -> [SystemAlert] {
        var alerts: [SystemAlert] = []
        let stamp = Int(now.timeIntervalSince1970)

        // CPU: satu app di atas ambang terus-menerus (jeda singkat di bawah ambang masih dihitung).
        if !s.topCPU.isEmpty {
            let loads = Dictionary(s.topCPU.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for key in Array(highSince.keys) where (loads[key]?.cpu ?? 0) < cpuPercent * 0.7 {
                highSince[key] = nil
                firedApps.remove(key)
            }
            for app in s.topCPU where app.cpu >= cpuPercent {
                let since = highSince[app.id] ?? now
                highSince[app.id] = since
                if now.timeIntervalSince(since) >= cpuSeconds, firedApps.insert(app.id).inserted {
                    alerts.append(SystemAlert(id: "cpu-\(app.id)-\(stamp)", kind: .cpu,
                                              critical: app.cpu >= cpuPercent * 2, app: app, snapshot: s))
                }
            }
        }

        // Memori & suhu: hanya saat naik ke level lebih buruk; kondisi saat app dibuka jadi titik awal.
        if let prev = lastPressure, s.pressure > prev, s.pressure != .normal {
            alerts.append(SystemAlert(id: "mem-\(stamp)", kind: .memory, critical: s.pressure == .critical,
                                      app: s.topMemory.first, snapshot: s))
        }
        lastPressure = s.pressure

        if let prev = lastThermal, s.thermal.rawValue > prev.rawValue, s.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            alerts.append(SystemAlert(id: "thermal-\(stamp)", kind: .thermal, critical: s.thermal == .critical,
                                      app: s.topCPU.first, snapshot: s))
        }
        lastThermal = s.thermal

        // Disk: sekali per hari selama masih sempit; aktif lagi setelah ruang kosong pulih.
        if let free = s.diskFree {
            let gb = Double(free) / 1_073_741_824
            let today = Calendar.current.startOfDay(for: now).timeIntervalSince1970
            let key = "diskAlertDay"
            if gb < diskFreeGB, !diskFired, UserDefaults.standard.double(forKey: key) != today {
                diskFired = true
                UserDefaults.standard.set(today, forKey: key)
                alerts.append(SystemAlert(id: "disk-\(stamp)", kind: .disk, critical: gb < diskFreeGB / 2,
                                          app: nil, snapshot: s))
            } else if gb > diskFreeGB + 2 {
                diskFired = false
            }
        }
        return alerts
    }
}

// MARK: - Aksi app

enum SystemApps {
    static func running(_ app: AppLoad) -> NSRunningApplication? {
        guard let id = app.bundleID, id != Bundle.main.bundleIdentifier, id != "com.apple.finder" else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first { $0.activationPolicy == .regular }
    }

    static func icon(_ app: AppLoad) -> NSImage? {
        guard let path = app.bundlePath else { return nil }
        return AppIcons.fileIcon(URL(fileURLWithPath: path))
    }

    static func openActivityMonitor() {
        AppIcons.open("com.apple.ActivityMonitor")
    }
}

// MARK: - Widget

final class SystemWidgetState: ObservableObject {
    static let shared = SystemWidgetState()
    @Published var byMemory = false
}

struct SystemWidget: View {
    @ObservedObject var model: NotchModel
    @ObservedObject private var state = SystemWidgetState.shared

    var body: some View {
        HStack(spacing: 10) {
            gaugesTile.frame(width: 236)
            appsTile
        }
    }

    private var s: SystemSnapshot? { model.systemStats }

    private var gaugesTile: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").font(.system(size: 11, weight: .semibold))
                Text("Sistem").font(.system(size: 12, weight: .semibold))
                Spacer()
                if let s, s.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    Label("Panas", systemImage: "thermometer.high")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(s.thermal == .critical ? UsageStyle.red : .orange)
                }
            }
            HStack(spacing: 0) {
                SystemGauge(title: "CPU", percent: s?.cpu ?? 0, tint: UsageStyle.color(s?.cpu ?? 0),
                            caption: s.map { "\(Int($0.cpu.rounded()))%" } ?? "–")
                SystemGauge(title: "RAM", percent: s?.memPercent ?? 0, tint: (s?.pressure ?? .normal).color,
                            caption: s.map { SystemFormat.bytes($0.memUsed) } ?? "–")
                SystemGauge(title: "Disk", percent: s?.diskPercent ?? 0, tint: UsageStyle.color(s?.diskPercent ?? 0),
                            caption: s?.diskFree.map { "sisa " + SystemFormat.bytes(UInt64(max(0, $0))) } ?? "–")
            }
            HStack(spacing: 10) {
                Label(SystemFormat.rate(s?.netIn), systemImage: "arrow.down")
                Label(SystemFormat.rate(s?.netOut), systemImage: "arrow.up")
            }
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(Palette.secondary)
            .frame(maxWidth: .infinity)
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Palette.tile, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var appsTile: some View {
        let apps = Array((state.byMemory ? s?.topMemory : s?.topCPU)?.prefix(3) ?? [])
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Paling berat").font(.system(size: 12, weight: .semibold))
                Spacer()
                HStack(spacing: 2) {
                    chip("CPU", on: !state.byMemory) { state.byMemory = false }
                    chip("Memori", on: state.byMemory) { state.byMemory = true }
                }
            }
            if apps.isEmpty {
                Text("Membaca…")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ForEach(apps) { SystemAppRow(app: $0, byMemory: state.byMemory) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.tile, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { withAnimation(islandSpring, action) }) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(on ? 0.18 : 0)))
                .foregroundStyle(on ? Color.white : Palette.secondary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct SystemGauge: View {
    let title: String
    let percent: Double
    let tint: Color
    let caption: String

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.15), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: max(0.02, min(1, percent / 100)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth, value: percent)
                Text(title)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Palette.secondary)
            }
            .frame(width: 38, height: 38)
            Text(caption)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }
}

struct SystemAppRow: View {
    let app: AppLoad
    let byMemory: Bool

    var body: some View {
        let running = SystemApps.running(app)
        HStack(spacing: 7) {
            Group {
                if let icon = SystemApps.icon(app) {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.secondary)
                }
            }
            .frame(width: 18, height: 18)
            Text(app.name)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(byMemory ? SystemFormat.bytes(app.memory) : "\(Int(app.cpu.rounded()))%")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(byMemory ? Color.white : UsageStyle.color(min(100, app.cpu)))
            if let running {
                Button { running.terminate() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.secondary)
                }
                .buttonStyle(PressScaleStyle())
                .help("Keluar dari \(app.name)")
            } else {
                Color.clear.frame(width: 12, height: 12)   // angka tetap sejajar dengan baris yang punya tombol
            }
        }
        .frame(height: 20)
        .contentShape(Rectangle())
        .contextMenu {
            if let running {
                Button("Keluar") { running.terminate() }
                Button("Keluar paksa") { running.forceTerminate() }
                Divider()
            }
            Button("Buka Monitor Aktivitas") { SystemApps.openActivityMonitor() }
        }
    }
}
